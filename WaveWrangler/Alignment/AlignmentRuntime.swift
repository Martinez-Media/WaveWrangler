import CryptoKit
import Foundation
import OSLog
import WWAlignPipeline
import WWCore
import WWDecode
import WWDerived
import WWEpisodeSetup
import WWSources
import WWTimeMap
import WWSpeech
import WWMix
import WWCommonEdit

actor AlignmentRuntime {
    enum AuditionTimebase: Sendable, Equatable {
        case acceptedTimeline, sourceTime
    }

    enum OverviewActivity: Sendable {
        case checkingCache, measuring

        var message: String {
            switch self {
            case .checkingCache: "Checking saved waveform data..."
            case .measuring: "Measuring an uncached recording; every covered sample contributes..."
            }
        }
    }

    struct Prepared: Sendable {
        var sources: [AlignmentSource]
        var snapshot: AlignmentInspectionSnapshot?
        var reconciliationWarning: String?
    }

    typealias AuditionClip = AlignmentAudioClip

    struct AuditionSourceFailure: LocalizedError {
        let source: SourceID
        let reason: String
        var errorDescription: String? { reason }
    }

    struct DependentCounts: Sendable, Equatable {
        var total: Int
        var stale: Int
    }

    let coordinator: DerivedJobCoordinator
    let pipeline: AlignmentPipeline
    private let showID: ShowID
    private let accessStore: any DeviceAccessStore
    nonisolated private var sourceAccess: AlignmentSourceAccess { AlignmentSourceAccess(store: accessStore) }
    private let access: SourceAccessContext
    private let mediaInspector: SourceMediaInspector
    private var sourceByEpoch: [EpisodeID: [RecordingEpochID: AlignmentSource]] = [:]
    private var reports: [EpisodeID: AlignmentAnalysisReport] = [:]
    private var reconciliationFailures: [EpisodeID: String] = [:]
    private var openedDocuments = OpenedDocumentPublications()
    private var publicationReconcilers: [EpisodeID: VerifiedDocumentReconciler] = [:]
    private let auditionPCM: AlignedAuditionPCMCache
    private var playbackDialogue = PlaybackDialogueCache()
    private let nativeSources: NativeSourcePreparation
    private var audioAssetWaveforms: [SourceID: AudioAssetWaveform] = [:]
    private let nativeCacheRoot: URL
    private var supplementalSchedulers: [EpisodeID: SupplementalClipScheduler] = [:]
    nonisolated let productionRetirements = ProductionPlaybackRetirements()
    #if DEBUG
    private var seededFixtureDependents: Set<EpisodeID> = []
    private var productionValidationHook: (@Sendable () async throws -> Void)?
    private var productionPrefetchHook: (@Sendable () async throws -> Void)?
    private(set) var productionRecipeConstructionCount = 0
    private(set) var programCompositionCount = 0

    func setProductionValidationHookForTesting(_ hook: (@Sendable () async throws -> Void)?) {
        productionValidationHook = hook
    }

    func setProductionPrefetchHookForTesting(_ hook: (@Sendable () async throws -> Void)?) {
        productionPrefetchHook = hook
    }

    nonisolated var nativeCacheRootForTesting: URL { nativeCacheRoot }
    #endif

    private init(
        showID: ShowID,
        accessStore: any DeviceAccessStore,
        access: SourceAccessContext,
        derived: DerivedAssetStore,
        nativeSources: NativeSourcePreparation, nativeCacheRoot: URL
    ) {
        self.showID = showID
        self.accessStore = accessStore
        self.access = access
        self.nativeSources = nativeSources
        self.nativeCacheRoot = nativeCacheRoot
        mediaInspector = SourceMediaInspector(accessStore: accessStore, access: access)
        coordinator = DerivedJobCoordinator(store: derived)
        auditionPCM = AlignedAuditionPCMCache(coordinator: coordinator)
        pipeline = AlignmentPipeline(coordinator: coordinator, decoder: SourceDecoder(access: access))
    }

    deinit {
        Task.detached(priority: .utility) { [root = nativeCacheRoot] in
            do {
                try FileManager.default.removeItem(at: root)
            } catch {
                Logger(subsystem: "com.brandonmartinez.wavewrangler", category: "ProductionPCM")
                    .error("Disposable supplemental PCM cache cleanup failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    nonisolated static func make(
        showID: ShowID,
        accessStore: any DeviceAccessStore,
        access: SourceAccessContext,
        nativeConfiguration: NativeSourcePreparation.Configuration = .init()
    ) async throws -> AlignmentRuntime {
        let root = PersistenceEnvironment.caches("Derived/\(showID)")
        let stores = try await Task.detached(priority: .userInitiated) {
            let derived = try DerivedAssetStore(root: root, sourceLocations: [])
            let nativeRoot = root.appendingPathComponent("production-\(UUID().uuidString)", isDirectory: true)
            let native = try NativeSourcePreparation(
                root: nativeRoot,
                sourceLocations: [], access: access, configuration: nativeConfiguration)
            return (derived, native, nativeRoot)
        }.value
        return AlignmentRuntime(
            showID: showID,
            accessStore: accessStore,
            access: access,
            derived: stores.0, nativeSources: stores.1, nativeCacheRoot: stores.2
        )
    }

    func inspect(model: ShowDocumentModel, episode episodeID: EpisodeID) async throws -> Prepared {
        sourceByEpoch[episodeID] = nil
        let records = model.episode(episodeID)?.alignmentSources ?? []
        let sources = try await resolveLocations(records)
        let byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        var byEpoch: [RecordingEpochID: AlignmentSource] = Dictionary(
            records.compactMap { record in
                guard let epoch = record.placement.epochID, let source = byID[record.id], source.availability == .on else { return nil }
                return (epoch, source)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let snapshot = await pipeline.inspect(model: model, episode: episodeID, sources: sources)
        for group in snapshot?.acceptedMap?.groups ?? [] {
            for placement in group.placements {
                guard let source = byID[placement.occurrence.source], source.availability == .on else { continue }
                for span in placement.spans { byEpoch[span.epoch] = source }
            }

        }
        try Task.checkCancellation()
        sourceByEpoch[episodeID] = byEpoch
        #if DEBUG
        await seedFixtureDependentIfRequested(model: model, episode: episodeID)
        #endif
        return Prepared(
            sources: sources,
            snapshot: snapshot,
            reconciliationWarning: reconciliationFailures[episodeID]
        )
    }

    func inspectMediaDetails(source: SourceID, permitProvisional: Bool = false) async throws -> SourceObservations {
        try await mediaInspector.inspect(
            DeviceAccessKey(showID: showID, sourceID: source), permitProvisional: permitProvisional)
    }

    func analyze(model: ShowDocumentModel, episode episodeID: EpisodeID) async throws -> AlignmentAnalysisReport {
        let sources = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        let authorization = sources
            .filter { $0.availability == .on }
            .map { ContentWorkAuthorization.explicitUserRequest(for: $0.id) }
        guard let report = await pipeline.analyze(
            model: model, episode: episodeID, sources: sources, authorizations: authorization
        ) else { throw AlignmentAcceptanceError.episodeNotFound(episodeID) }
        reports[episodeID] = report
        return report
    }

    func analyzeTracks(
        model: ShowDocumentModel, episode episodeID: EpisodeID
    ) async throws -> AlignmentAnalysisReport {
        let sources = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        let authorization = sources.filter { $0.availability == .on }
            .map { ContentWorkAuthorization.explicitUserRequest(for: $0.id) }
        if model.episode(episodeID)?.alignment?.acceptedRevision != nil {
            try await pipeline.activate(model: model, episode: episodeID)
        }
        return try await pipeline.analyzeTracks(
            model: model, episode: episodeID, sources: sources, authorizations: authorization
        )
    }

    func acceptTracks(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        report: AlignmentAnalysisReport, selected: Set<RecordingEpochID>,
        adaptive: Set<RecordingEpochID>, estimated: Set<RecordingEpochID>
    ) async throws -> AcceptedAlignment {
        let sources = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        let authorizations = sources.filter { $0.availability == .on }
            .map { ContentWorkAuthorization.explicitUserRequest(for: $0.id) }
        let decisions = Dictionary(uniqueKeysWithValues: selected.map {
            ($0, EpochMapDecision.acceptProposal())
        })
        return try await pipeline.accept(
            model: model, episode: episodeID, report: report, decisions: decisions,
            replacingAlignment: true,
            adaptiveSelections: Dictionary(uniqueKeysWithValues: adaptive.map { ($0, estimated.contains($0)) }),
            sources: sources, authorizations: authorizations
        )
    }

    func analyzeSpeaker(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        targetEpoch: RecordingEpochID, speaker: SpeakerID,
        referenceSource: SourceID, targetSource: SourceID, quickMatch: Bool = false
    ) async throws -> AlignmentAnalysisReport {
        let sources = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        let authorization = sources.filter { $0.availability == .on }
            .map { ContentWorkAuthorization.explicitUserRequest(for: $0.id) }
        if model.episode(episodeID)?.alignment?.acceptedRevision != nil {
            try await pipeline.activate(model: model, episode: episodeID)
        }
        let report = try await pipeline.analyzeSpeaker(
            model: model, episode: episodeID, sources: sources, authorizations: authorization,
            targetEpoch: targetEpoch, speaker: speaker,
            referenceSource: referenceSource, targetSource: targetSource, quickMatch: quickMatch
        )
        reports[episodeID] = report
        return report
    }

    func prepareManual(model: ShowDocumentModel, episode episodeID: EpisodeID) async throws -> AlignmentAnalysisReport {
        let sources = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        let authorizations = sources.filter { $0.availability == .on }
            .map { ContentWorkAuthorization.explicitUserRequest(for: $0.id) }
        let report = try await pipeline.prepareManual(
            model: model, episode: episodeID, sources: sources, authorizations: authorizations
        )
        reports[episodeID] = report
        return report
    }

    func analyzeAdaptiveSpeaker(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        targetEpoch: RecordingEpochID, pair: SpeakerMatchOption,
        progress: @escaping @Sendable (Double) async -> Void
    ) async throws -> AdaptiveAnalysisRecord {
        let sources = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        let authorizations = sources.filter { $0.availability == .on }
            .map { ContentWorkAuthorization.explicitUserRequest(for: $0.id) }
        if model.episode(episodeID)?.alignment?.acceptedRevision != nil {
            try await pipeline.activate(model: model, episode: episodeID)
        }
        return try await pipeline.analyzeAdaptiveSpeaker(
            model: model, episode: episodeID, sources: sources, authorizations: authorizations,
            targetEpoch: targetEpoch, speaker: pair.speaker,
            referenceSource: pair.reference.source, targetSource: pair.target, progress: progress
        )
    }

    func shiftGroup(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        group: RecorderGroupID, microseconds: Int64
    ) async throws -> AcceptedAlignment {
        _ = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        return try await pipeline.shiftAcceptedGroup(
            model: model, episode: episodeID, group: group, microseconds: microseconds
        )
    }

    func acceptAdaptive(
        model: ShowDocumentModel, episode episodeID: EpisodeID, record: AdaptiveAnalysisRecord,
        includeEstimated: Bool = true
    ) async throws -> AcceptedAlignment {
        let sources = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        let authorizations = sources.filter { $0.availability == .on }
            .map { ContentWorkAuthorization.explicitUserRequest(for: $0.id) }
        return try await pipeline.acceptAdaptive(model: model, episode: episodeID, record: record,
            sources: sources, authorizations: authorizations, includeEstimated: includeEstimated)
    }

    func acceptAdaptiveOffset(
        model: ShowDocumentModel, episode episodeID: EpisodeID, record: AdaptiveAnalysisRecord
    ) async throws -> AcceptedAlignment {
        let sources = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        let authorizations = sources.filter { $0.availability == .on }
            .map { ContentWorkAuthorization.explicitUserRequest(for: $0.id) }
        return try await pipeline.acceptAdaptiveOffset(model: model, episode: episodeID, record: record,
            sources: sources, authorizations: authorizations)
    }

    func removeAdaptive(
        model: ShowDocumentModel, episode episodeID: EpisodeID, source: SourceID
    ) async throws -> AcceptedAlignment {
        _ = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        return try await pipeline.removeAdaptiveCorrection(model: model, episode: episodeID, source: source)
    }

    func preserveAdaptiveAudio(
        model: ShowDocumentModel, episode episodeID: EpisodeID, source: SourceID
    ) async throws -> AcceptedAlignment {
        _ = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        return try await pipeline.preserveAdaptiveAudio(model: model, episode: episodeID, source: source)
    }

    func reviewSavedProposal(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        decisions: [RecordingEpochID: EpochMapDecision]
    ) async throws -> AcceptedAlignment {
        _ = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        return try await pipeline.reviseAcceptedMap(model: model, episode: episodeID, decisions: decisions)
    }

    func accept(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        decisions: [RecordingEpochID: EpochMapDecision],
        requiringPlacementOf source: SourceID? = nil
    ) async throws -> AcceptedAlignment {
        let acceptsProposal = decisions.values.contains {
            switch $0 {
            case .acceptProposal, .extendProposalToEpoch, .acceptProposalOffsetOnly: true
            default: false
            }
        }
        if acceptsProposal, let report = reports[episodeID] {
            _ = try await resolveSources(model.episode(episodeID)?.sources ?? [])
            return try await pipeline.accept(model: model, episode: episodeID, report: report, decisions: decisions)
        }
        if model.episode(episodeID)?.alignment?.acceptedRevision != nil {
            _ = try await resolveSources(model.episode(episodeID)?.sources ?? [])
            if let source {
                guard decisions.count == 1, let epoch = decisions.keys.first,
                      let report = reports[episodeID],
                      let planned = report.plan.epoch(epoch), planned.sources.contains(source),
                      report.facts[source] != nil
                else { throw AlignmentAcceptanceError.invalidMap("The selected recording has no eligible manual placement.") }
                let prior = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
                let alreadyPlaced = prior.groups.contains { group in
                    group.group == planned.group && group.placements.contains {
                        $0.occurrence.source == source && $0.spans.contains { $0.epoch == epoch }
                    }
                }
                if !alreadyPlaced {
                    let accepted = try await pipeline.accept(
                        model: model, episode: episodeID, report: report, decisions: decisions
                    )
                    guard accepted.map.reference == prior.reference,
                          prior.groups.allSatisfy({ oldGroup in
                              guard let updated = accepted.map.groups.first(where: { $0.group == oldGroup.group }) else {
                                  return false
                              }
                              return oldGroup.epochs.allSatisfy { oldEpoch in
                                  oldEpoch.epoch == epoch || updated.epochs.first(where: {
                                      $0.epoch == oldEpoch.epoch
                                  })?.mapping == oldEpoch.mapping
                              } && oldGroup.placements.allSatisfy { oldPlacement in
                                  updated.placements.contains(oldPlacement)
                              }
                          })
                    else {
                        throw AlignmentAcceptanceError.invalidMap(
                            "Adding this recording would change other accepted timing; no move was saved."
                        )
                    }
                    try Self.requireMappedPlacement(source: source, epoch: epoch, group: planned.group, map: accepted.map)
                    return accepted
                }
                let accepted = try await pipeline.reviseAcceptedMap(
                    model: model, episode: episodeID, decisions: decisions
                )
                try Self.requireMappedPlacement(source: source, epoch: epoch, group: planned.group, map: accepted.map)
                return accepted
            }
            return try await pipeline.reviseAcceptedMap(model: model, episode: episodeID, decisions: decisions)
        }
        guard let report = reports[episodeID] else { throw AlignmentAcceptanceError.noReference }
        let accepted = try await pipeline.accept(model: model, episode: episodeID, report: report, decisions: decisions)
        if let source, let epoch = decisions.keys.first, let planned = report.plan.epoch(epoch) {
            try Self.requireMappedPlacement(source: source, epoch: epoch, group: planned.group, map: accepted.map)
        }
        return accepted
    }

    private static func requireMappedPlacement(
        source: SourceID, epoch: RecordingEpochID, group: RecorderGroupID, map: AlignedTimelineMap
    ) throws {
        guard let groupMap = map.groups.first(where: { $0.group == group }),
              groupMap.placements.contains(where: {
                  $0.occurrence.source == source && $0.spans.contains { $0.epoch == epoch }
              }),
              let mapping = groupMap.epochs.first(where: { $0.epoch == epoch })?.mapping,
              case .mapped = mapping
        else { throw AlignmentAcceptanceError.noPlaceableSource(epoch) }
    }

    func split(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        group: RecorderGroupID,
        source: SourceID,
        epoch: RecordingEpochID,
        frame: Int64,
        newEpoch: RecordingEpochID
    ) async throws -> AcceptedAlignment {
        _ = try await resolveSources(model.episode(episodeID)?.sources ?? [])
        return try await pipeline.splitAcceptedOccurrence(
            model: model, episode: episodeID, group: group, source: source,
            epoch: epoch, frame: frame, newEpoch: newEpoch
        )
    }

    func states(model: ShowDocumentModel, episode episodeID: EpisodeID) async -> [EpochAlignmentState] {
        guard let report = reports[episodeID] else { return [] }
        return await pipeline.states(model: model, episode: episodeID, report: report)
    }

    func activate(model: ShowDocumentModel, episode episodeID: EpisodeID) async throws {
        guard let episode = model.episode(episodeID) else {
            try await pipeline.activate(model: model, episode: episodeID)
            return
        }
        if episode.alignment?.acceptedRevision == nil { reports[episodeID] = nil }
        let reconciler = publicationReconciler(for: episodeID)
        _ = try await reconciler.reconcile(
            resolve: { [self] in
                if episode.alignment?.acceptedRevision != nil {
                    _ = try await resolveSources(episode.sources)
                }
            },
            publish: { [self] in
                try await pipeline.activate(model: model, episode: episodeID)
            }
        )
    }

    func activate(_ accepted: AcceptedAlignment) async throws {
        let episodeID = accepted.revision.episode
        let reconciler = publicationReconciler(for: episodeID)
        _ = try await reconciler.reconcile(
            resolve: {},
            publish: { [self] in
                try await pipeline.activate(accepted)
            }
        )
    }

    /// Reconciles only the model independently verified by the document open path. This performs metadata-only
    /// source revision verification through the gateway, never decode or analysis, before publishing identity.
    func activateOpened(
        _ model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        documentID: ObjectIdentifier,
        publication: PublicationStamp
    ) async {
        guard let episode = model.episode(episodeID) else { return }
        guard openedDocuments.begin(
            episode: episodeID, documentID: documentID, publication: publication
        ) else { return }
        let reconciler = publicationReconciler(for: episodeID)
        do {
            let published = try await reconciler.reconcile(
                resolve: { [self] in
                    if episode.alignment?.acceptedRevision != nil {
                        _ = try await resolveSources(episode.sources)
                    }
                },
                publish: { [self] in
                    try await pipeline.activate(model: model, episode: episodeID)
                }
            )
            if openedDocuments.owns(episode: episodeID, documentID: documentID, publication: publication) {
                if published {
                    reconciliationFailures[episodeID] = nil
                } else {
                    openedDocuments.retry(episode: episodeID, documentID: documentID, publication: publication)
                }
            }
        } catch {
            if openedDocuments.owns(episode: episodeID, documentID: documentID, publication: publication) {
                openedDocuments.retry(episode: episodeID, documentID: documentID, publication: publication)
                if !(error is CancellationError) {
                    reconciliationFailures[episodeID] = String(describing: error)
                }
            }
        }
    }

    func audition(
        episode episodeID: EpisodeID,
        epoch: RecordingEpochID,
        startSeconds: Double,
        durationSeconds: Double,
        inputGains: [RecordingInputGain] = [],
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> AuditionClip {
        guard let source = sourceByEpoch[episodeID]?[epoch] else { throw DecodeFailure.notFound }
        guard inputGains.allSatisfy(\.isValid) else { throw MixerFailure.invalidRecipe("invalid recording input gain") }
        return try await pipeline.decoder.withDecodingCursor(source.url, source: source.id) { cursor in
            let sampleRate = Double(cursor.interpretation.sourceSampleRate)
            guard !inputGains.contains(where: { $0.source == source.id
                && $0.channel >= cursor.interpretation.channelCount }) else {
                throw MixerFailure.unresolvedChannel(source.id)
            }
            let range = try AlignmentAuditionRequest.frameRange(
                startSeconds: startSeconds,
                durationSeconds: durationSeconds,
                sampleRate: sampleRate,
                availableFrames: cursor.interpretation.frames.validFrames
            )
            var samples: [Float] = []
            samples.reserveCapacity(range.count)
            let channelGains = (0..<cursor.interpretation.channelCount).map { channel in
                let db = inputGains.first { $0.source == source.id && $0.channel == channel }?.gainDB ?? 0
                return Float(pow(10, db / 20))
            }
            var lastReportedProgress = -1.0
            if range.lowerBound > 0 { progress(0) }
            while await cursor.position < range.upperBound, let chunk = try await cursor.next() {
                try Task.checkCancellation()
                let position = await cursor.position
                if position < range.lowerBound {
                    let value = AlignmentAuditionRequest.seekProgress(
                        position: position,
                        target: range.lowerBound
                    )
                    if value - lastReportedProgress >= 0.01 {
                        progress(value)
                        lastReportedProgress = value
                    }
                } else if lastReportedProgress < 1 {
                    progress(1)
                    lastReportedProgress = 1
                }
                let chunkStart = chunk.firstSourceFrame
                let (chunkEnd, overflow) = chunkStart.addingReportingOverflow(Int64(chunk.frameCount))
                guard !overflow else {
                    throw AlignmentAuditionRequestError.tooManyFrames(
                        maximum: AlignmentAuditionRequest.maximumFrameCount
                    )
                }
                let lo = max(range.lowerBound, chunkStart)
                let hi = min(range.upperBound, chunkEnd)
                guard hi > lo else { continue }
                let first = Int(lo - chunkStart)
                let count = Int(hi - lo)
                for frame in first..<(first + count) {
                    var sum: Float = 0
                    for channel in 0..<chunk.channelCount {
                        sum += chunk.samples[channel * chunk.frameCount + frame] * channelGains[channel]
                    }
                    samples.append(sum / Float(chunk.channelCount))
                }
            }
            try await cursor.verifyUnchanged()
            guard samples.allSatisfy(\.isFinite) else { throw MixerFailure.nonfinitePCM }
            return AuditionClip(sampleRate: sampleRate, samples: samples)
        }
    }

    func waveformTracks(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        startSeconds: Double, durationSeconds: Double, overview: Bool = false,
        onlySources: Set<SourceID>? = nil, decodedChannels: [SourceID: Int] = [:],
        revealingCut: UUID? = nil,
        presentation: AudioTimelineProjection? = nil,
        overviewActivity: @escaping @Sendable (OverviewActivity) async throws -> Void = { _ in },
        progress: @escaping @Sendable (Double) async throws -> Void = { _ in }
    ) async throws -> AlignmentWaveformLoad {
        guard let episode = model.episode(episodeID) else {
            throw AlignmentAcceptanceError.episodeNotFound(episodeID)
        }
        let sources = try await resolveSources(episode.sources)
        var map: AlignedTimelineMap?
        var mapWarning: String?
        if episode.alignment?.acceptedRevision != nil {
            do {
                try await pipeline.activate(model: model, episode: episodeID)
                map = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
            } catch {
                try Task.checkCancellation()
                mapWarning = "Stored timing is unavailable: \(error). These are unplaced source-origin previews."
            }
        }
        var tracks: [AlignmentWaveformTrack] = []
        var refusals: [AlignmentWaveformRefusal] = []
        var admissions: [SourceID: WaveformSourceAdmission] = [:]
        let selectedSources = episode.alignmentSources.filter { onlySources?.contains($0.id) ?? true }
        for (index, record) in selectedSources.enumerated() {
            try Task.checkCancellation()
            guard let groupID = record.placement.recorderGroupID,
                  let epochID = record.placement.epochID,
                  let group = episode.recorderGroup(groupID)
            else { continue }
            do {
                let admission = try await waveformSource(record.id, sources: sources)
                let decodedChannel = decodedChannels[record.id]
                    ?? AlignmentWaveformProjection.displayChannel(for: record.id, in: episode)
                let envelope: WaveformEnvelope
                var overviewKey: DerivedAssetKey?
                if overview {
                    let cached = try await cachedOverview(
                        admission: admission, episode: episode, group: groupID, map: map,
                        sourceIndex: index, sourceCount: selectedSources.count,
                        decodedChannel: decodedChannel, activity: overviewActivity, progress: progress
                    )
                    envelope = cached.envelope
                    overviewKey = cached.key
                } else {
                    let sourceMap = map?.groups.first(where: {
                        $0.group == groupID && $0.placements.contains(where: { $0.occurrence.source == record.id })
                    })
                    let correction = episode.alignment?.acceptedMap?.sourceCorrections?.first { $0.source == record.id }
                    guard startSeconds.isFinite, durationSeconds.isFinite, durationSeconds > 0,
                          durationSeconds <= 30, abs(startSeconds) <= 86_400 else {
                        throw WaveformWindowError.invalidWindow
                    }
                    let rate = Double(ManualEpisodeCut.frameRate)
                    let first = Int64(floor(startSeconds * rate))
                    let hasAlignedTiming = map != nil && (sourceMap != nil || correction != nil)
                    let cuts = !hasAlignedTiming
                        ? .unedited : try episode.manualCutTimeline(revealing: revealingCut)
                    let requestedFrames = first..<(first + Int64(ceil(durationSeconds * rate)))
                    let ranges = hasAlignedTiming
                        ? presentation?.alignedSegments(forDisplayFrames: requestedFrames).map(\.aligned)
                            ?? cuts.alignedRanges(forEditedFrames: requestedFrames)
                        : [requestedFrames]
                    var pieces: [WaveformEnvelope] = []
                    for range in ranges {
                        pieces.append(try await WaveformWindowReader.readWindow(
                            sourceURL: admission.url, source: record.id,
                            matching: admission.witness, decoder: pipeline.decoder,
                            startSeconds: Double(range.lowerBound) / rate,
                            durationSeconds: Double(range.count) / rate,
                            groupMap: sourceMap, sourceCorrection: correction,
                            decodedChannel: decodedChannel
                        ))
                    }
                    if let first = pieces.first {
                        envelope = WaveformEnvelope(source: first.source, sampleRate: first.sampleRate,
                            channelCount: first.channelCount, totalFrames: first.totalFrames, bins: pieces.flatMap(\.bins))
                    } else {
                        let format = try await AlignedAuditionWindowReader.inspectFormat(
                            sourceURL: admission.url, source: record.id, matching: admission.witness, decoder: pipeline.decoder)
                        envelope = .init(source: record.id, sampleRate: format.sourceSampleRate,
                            channelCount: format.channelCount, totalFrames: format.frames.validFrames, bins: [])
                    }
                }
                try await reverify(admission)
                admissions[record.id] = admission
                tracks.append(AlignmentWaveformTrack(
                    group: groupID, epoch: epochID, name: record.displayNameHint,
                    groupName: group.name, envelope: envelope, sourceIdentity: admission.witness,
                    overviewCacheKey: overviewKey, decodedChannel: decodedChannel
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                refusals.append(AlignmentWaveformRefusal(
                    id: record.id, name: record.displayNameHint,
                    reason: error is LocalizedError ? error.localizedDescription : String(describing: error)
                ))
            }
        }
        for track in tracks {
            guard let admission = admissions[track.id] else { throw DecodeFailure.sourceIdentityMismatch }
            try await reverify(admission)
        }
        if map != nil {
            _ = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        }
        return AlignmentWaveformLoad(tracks: tracks, refusals: refusals, map: map, mapWarning: mapWarning)
    }

    /// Timing-only edits reuse source-coordinate bins, but only after fresh gateway identity checks.
    func revalidateWaveforms(
        model: ShowDocumentModel, episode episodeID: EpisodeID, tracks retained: [AlignmentWaveformTrack]
    ) async throws -> AlignedTimelineMap? {
        guard let episode = model.episode(episodeID) else {
            throw AlignmentAcceptanceError.episodeNotFound(episodeID)
        }
        let sources = try await resolveSources(episode.sources)
        var admissions: [SourceID: WaveformSourceAdmission] = [:]
        for track in retained {
            try Task.checkCancellation()
            let admission: WaveformSourceAdmission
            if let existing = admissions[track.id] {
                admission = existing
            } else {
                admission = try await waveformSource(track.id, sources: sources)
                admissions[track.id] = admission
            }
            guard track.sourceIdentity == admission.witness else { throw DecodeFailure.sourceIdentityMismatch }
        }
        let map: AlignedTimelineMap?
        if episode.alignment?.acceptedRevision != nil {
            try await pipeline.activate(model: model, episode: episodeID)
            map = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        } else {
            map = nil
        }
        for admission in admissions.values { try await reverify(admission) }
        return map
    }

    private func cachedOverview(
        admission: WaveformSourceAdmission, episode: Episode, group: RecorderGroupID,
        map: AlignedTimelineMap?, sourceIndex: Int, sourceCount: Int, decodedChannel: Int?,
        activity: @escaping @Sendable (OverviewActivity) async throws -> Void,
        progress: @escaping @Sendable (Double) async throws -> Void
    ) async throws -> (envelope: WaveformEnvelope, key: DerivedAssetKey) {
        guard let fingerprint = admission.record.recordedIdentity?.fingerprint else {
            throw DecodeFailure.sourceIdentityMismatch
        }
        let channelSuffix = decodedChannel.map { ".channel.\($0)" } ?? ""
        let asset = AssetSpec(
            kind: "ww.waveform.overview\(channelSuffix)", revision: WaveformWindowReader.overviewRecipeRevision)
        let source = admission.key.sourceID
        let groupMap = map?.groups.first(where: {
            $0.group == group && $0.placements.contains(where: { $0.occurrence.source == source })
        })
        let correction = episode.alignment?.acceptedMap?.sourceCorrections?.first { $0.source == source }
        let coverage = try WaveformWindowReader.overviewCoverage(source: source, groupMap: groupMap, sourceCorrection: correction)
        let coverageDigest = coverage.map { ranges in
            let description = ranges.map { "\($0.lowerBound):\($0.upperBound)" }.joined(separator: ",")
            return SHA256.hash(data: Data(description.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        let key = DerivedAssetKey(
            asset: asset, sources: [.metadata(source, fingerprint: fingerprint)],
            format: .current, coverage: coverageDigest
        )
        let slot = DerivedSlot("ww.waveform.overview.\(episode.id).\(source)\(channelSuffix)")
        await coordinator.setAssetRevision(asset)
        let pipeline = pipeline
        let accessStore = accessStore
        let sourceCount = max(1, sourceCount)
        try await activity(.checkingCache)
        let job = await coordinator.submit(slot, key: key) {
            try await activity(.measuring)
            return try await pipeline.waveformOverviewPayload(
                sourceURL: admission.url, source: source,
                matching: admission.witness, groupMap: groupMap, sourceCorrection: correction,
                decodedChannel: decodedChannel
            ) { fraction in
                guard try await accessStore.record(for: admission.key) == admission.record else {
                    throw DecodeFailure.sourceIdentityMismatch
                }
                try await progress((Double(sourceIndex) + fraction) / Double(sourceCount))
            }
        }
        switch await job.outcome {
        case .published, .reused: break
        case .canceled: throw CancellationError()
        case .discardedStale: throw DecodeFailure.sourceIdentityMismatch
        case let .failed(reason): throw SourceAdmissionError(reason: reason)
        }
        guard let payload = await coordinator.readyPayload(for: slot, matching: key),
              let envelope = try? JSONDecoder().decode(WaveformEnvelope.self, from: payload),
              envelope.source == source, envelope.sampleRate > 0, envelope.channelCount > 0,
              envelope.totalFrames >= 0, envelope.bins.count <= WaveformWindowReader.maximumOverviewBins,
              envelope.bins.allSatisfy({
                  $0.firstFrame >= 0 && $0.firstFrame < $0.endFrame
                      && $0.endFrame <= envelope.totalFrames
                      && $0.minimum.isFinite && $0.maximum.isFinite
                      && $0.minimum <= $0.maximum
              })
        else { throw SourceAdmissionError(reason: "The cached waveform overview is invalid; refresh its source.") }
        try WaveformWindowReader.verifyOverviewCoverage(envelope: envelope, groupMap: groupMap, sourceCorrection: correction)
        try await reverify(admission)
        try await progress(Double(sourceIndex + 1) / Double(sourceCount))
        return (envelope, key)
    }

    func prepareWaveformOverview(load: AlignmentWaveformLoad, episode: Episode?,
                                cuts: ManualCutTimeline, mappedOnly: Bool = false,
                                projection: AudioTimelineProjection? = nil) async throws -> AlignmentWaveformProjection.Prepared {
        try await AlignmentWaveformProjection.prepare(load: load, episode: episode, cuts: cuts, mappedOnly: mappedOnly,
            cache: AlignmentWaveformPreparationCache(coordinator: coordinator), projection: projection,
            retainingAlignedIndices: true)
    }

    private struct WaveformSourceAdmission: Sendable {
        let key: DeviceAccessKey
        let record: DeviceAccessRecord
        let url: URL
        let witness: RawSourceIdentity
    }

    func analyzeInputGain(
        model: ShowDocumentModel, episode episodeID: EpisodeID, speaker: SpeakerID,
        targetDBFS: Double,
        validateSelection: @escaping @Sendable () async throws -> Void,
        progress: @escaping @Sendable (Double) async throws -> Void
    ) async throws -> AutoInputGainResult {
        guard model.show.id == showID, let episode = model.episode(episodeID),
              let assignment = episode.assignment(for: speaker),
              assignment.primaryConfirmation == .userConfirmed,
              let primary = assignment.primary, let channel = primary.channel.value,
              let source = episode.source(primary.sourceID), source.isRecording,
              source.role == .primary, source.roleConfirmation == .userConfirmed,
              let snapshots = accessStore as? any DeviceAccessSnapshotStore
        else { throw AutoInputGainFailure.notAuthorized }
        try await validateSelection()
        let sources = try await resolveSources([source])
        let admission = try await waveformSource(source.id, sources: sources)
        guard let snapshot = try await snapshots.snapshot(for: admission.key),
              snapshot.mutationGeneration != nil, snapshot.record == admission.record else {
            throw AutoInputGainFailure.notAuthorized
        }
        let read = SourceReadAdmission(source: source.id, location: admission.url, witness: admission.witness,
            authorization: .explicitUserRequest(for: source.id), availability: .on) { [self] in
                try await validateSelection()
                try await validateSourceAccess(admission, snapshot: snapshot)
            }
        return try await AutoInputGainAnalysis.analyze(
            read, decoder: pipeline.decoder, channel: channel, targetDBFS: targetDBFS, progress: progress)
    }

    private struct SourceAdmissionError: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    private func waveformSource(
        _ source: SourceID, sources: [AlignmentSource]
    ) async throws -> WaveformSourceAdmission {
        guard let resolved = sources.first(where: { $0.id == source }), resolved.availability == .on else {
            let key = DeviceAccessKey(showID: showID, sourceID: source)
            let record = try await accessStore.record(for: key)
            let observation = SourceAvailabilityEvaluator(context: access).evaluate(
                key: key, record: record, setting: .on
            ).observation
            throw SourceAdmissionError(reason: WWSourcesStatusMapping.audioAdmissionIssue(observation)
                ?? "Source details changed during admission. Check this source in Setup and reload its audio.")
        }
        let key = DeviceAccessKey(showID: showID, sourceID: source)
        guard let record = try await accessStore.record(for: key),
              let fingerprint = record.recordedIdentity?.fingerprint
        else { throw DecodeFailure.sourceIdentityMismatch }
        let witness = try await pipeline.decoder.captureRawIdentity(resolved.url, matching: fingerprint)
        let admission = WaveformSourceAdmission(key: key, record: record, url: resolved.url, witness: witness)
        try await reverify(admission)
        return admission
    }

    private func reverify(_ admission: WaveformSourceAdmission, supplementalAudio: Bool = false) async throws {
        guard try await accessStore.record(for: admission.key) == admission.record,
              let fingerprint = admission.record.recordedIdentity?.fingerprint
        else { throw DecodeFailure.sourceIdentityMismatch }
        let present = try await pipeline.decoder.captureRawIdentity(admission.url, matching: fingerprint,
                                                                    supplementalAudio: supplementalAudio)
        guard present == admission.witness,
              try await accessStore.record(for: admission.key) == admission.record
        else { throw DecodeFailure.sourceIdentityMismatch }
        try Task.checkCancellation()
    }

    func alignedAudition(
        model: ShowDocumentModel, episode episodeID: EpisodeID, target: SourceID,
        targetChannel: Int, startSeconds: Double, durationSeconds: Double
    ) async throws -> AuditionClip {
        guard let episode = model.episode(episodeID) else {
            throw AlignmentAcceptanceError.episodeNotFound(episodeID)
        }
        let sources = try await resolveSources(episode.sources)
        try await pipeline.activate(model: model, episode: episodeID)
        let map = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        guard let referenceGroup = map.groups.first(where: { $0.group == map.reference.group }),
              let reference = referenceGroup.placements.first(where: { $0.occurrence.id == map.reference.occurrence }),
              reference.occurrence.source != target
        else { throw AlignmentAcceptanceError.noReference }
        let referenceAdmission = try await waveformSource(reference.occurrence.source, sources: sources)
        let targetAdmission = try await waveformSource(target, sources: sources)
        let left = try await AlignedAuditionWindowReader.readWindow(
            sourceURL: referenceAdmission.url, source: reference.occurrence.source,
            matching: referenceAdmission.witness, decoder: pipeline.decoder, groupMap: referenceGroup,
            decodedChannel: 0, startSeconds: startSeconds, durationSeconds: durationSeconds
        )
        let right: [Float]
        if episode.alignment?.acceptedMap?.sourceCorrections?.contains(where: { $0.source == target }) == true {
            let channels = try await pipeline.adaptiveAudioWindow(model: model, episode: episodeID, source: target,
                sourceURL: targetAdmission.url, matching: targetAdmission.witness,
                startSeconds: startSeconds, durationSeconds: durationSeconds)
            guard channels.indices.contains(targetChannel) else { throw WaveformWindowError.invalidSamples }
            right = channels[targetChannel]
        } else {
            guard let targetGroup = map.groups.first(where: { $0.placements.contains(where: { $0.occurrence.source == target }) })
            else { throw AlignmentAcceptanceError.noReference }
            right = try await AlignedAuditionWindowReader.readWindow(
                sourceURL: targetAdmission.url, source: target, matching: targetAdmission.witness,
                decoder: pipeline.decoder, groupMap: targetGroup, decodedChannel: targetChannel,
                startSeconds: startSeconds, durationSeconds: durationSeconds)
        }
        try await reverify(referenceAdmission)
        try await reverify(targetAdmission)
        _ = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        guard left.count == right.count else { throw WaveformWindowError.invalidSamples }
        let leftGain = Float(pow(10, (episode.mix?.inputGainDB(for: reference.occurrence.source, channel: 0) ?? 0) / 20))
        let rightGain = Float(pow(10, (episode.mix?.inputGainDB(for: target, channel: targetChannel) ?? 0) / 20))
        let samples = left.map { $0 * leftGain } + right.map { $0 * rightGain }
        guard samples.allSatisfy(\.isFinite) else { throw MixerFailure.nonfinitePCM }
        return AuditionClip(
            sampleRate: Double(AlignedAuditionWindowReader.outputRate), samples: samples, channelCount: 2)
    }

    func sourceAudition(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        source: SourceID, startSeconds: Double, durationSeconds: Double
    ) async throws -> AuditionClip {
        guard startSeconds.isFinite, (-86_400...86_400).contains(startSeconds),
              durationSeconds.isFinite, durationSeconds > 0,
              durationSeconds <= AlignedAuditionWindowReader.maximumDurationSeconds else {
            throw WaveformWindowError.invalidWindow
        }
        let rate = Double(AlignedAuditionWindowReader.outputRate)
        let first = Int64(floor(startSeconds * rate))
        let frames = first..<(first + Int64(ceil(durationSeconds * rate)))
        let clips = try await sourceAuditions(
            model: model, episode: episodeID, sources: [source], outputFrames: frames
        )
        guard let clip = clips[source] else { throw WaveformWindowError.invalidSamples }
        return clip
    }

    @concurrent
    nonisolated private func playbackInput(
        _ id: SourceID, episode: Episode, sources: [AlignmentSource],
        session: PlaybackVerification, supplemental: Bool = false
    ) async throws -> PlaybackVerification.Input {
        if let prior = session.input(id) {
            guard prior.supplemental == supplemental else { throw MixerFailure.staleDependencies }
            return prior
        }
        guard let store = accessStore as? any DeviceAccessSnapshotStore else { throw MixerFailure.staleDependencies }
        let key = DeviceAccessKey(showID: showID, sourceID: id)
        let started = ContinuousClock.now
        let url: URL
        let witness: RawSourceIdentity
        let snapshot: DeviceAccessSnapshot
        guard let initial = try await store.snapshot(for: key),
              let fingerprint = initial.record.recordedIdentity?.fingerprint else { throw DecodeFailure.sourceIdentityMismatch }
        if supplemental {
            guard episode.source(id)?.purpose == .supplementalAudio else { throw MixerFailure.staleDependencies }
            let evaluation = SourceAvailabilityEvaluator(context: access).evaluate(
                key: key, record: initial.record, setting: .on, supplementalAudio: true)
            guard let resolved = evaluation.resolvedURL, evaluation.observation.access == .granted,
                  evaluation.observation.identity == .matchesRecorded, evaluation.observation.residency == .local
            else { throw NativeSourcePreparationFailure.notAuthorized }
            if let refreshed = evaluation.refreshedRecord {
                guard let conditional = store as? any DeviceAccessConditionalStore,
                      let updated = try await conditional.replace(refreshed, matching: initial)
                else { throw MixerFailure.staleDependencies }
                snapshot = updated
            } else {
                snapshot = initial
            }
            url = resolved
        } else {
            guard session.resolvedAccess(key) == initial,
                  let source = sources.first(where: { $0.id == id }), source.availability == .on,
                  source.recordedFingerprint == fingerprint else { throw DecodeFailure.sourceIdentityMismatch }
            snapshot = initial
            url = source.url
        }
        witness = try await pipeline.decoder.captureRawIdentity(url, matching: fingerprint, supplementalAudio: supplemental)
        if supplemental, snapshot.record.recordedIdentity?.rawWitness?.matchesSupplementalOriginal(witness) != true {
            throw NativeSourcePreparationFailure.notAuthorized
        }
        guard try await store.snapshot(for: key) == snapshot else { throw MixerFailure.staleDependencies }
        session.startup.checked(.witness, since: started)
        let formatStart = ContinuousClock.now
        let format = try await AlignedAuditionWindowReader.inspectFormat(
            sourceURL: url, source: id, matching: witness, decoder: pipeline.decoder)
        session.startup.checked(.format, since: formatStart)
        let watchStart = ContinuousClock.now
        let observation = try await pipeline.decoder.checkPlaybackIdentity(url, matching: witness) { [weak session] in
            session?.changed()
        }
        session.startup.checked(.identity, since: watchStart)
        guard try await store.snapshot(for: key) == snapshot else { throw MixerFailure.staleDependencies }
        let input = PlaybackVerification.Input(access: snapshot, location: url,
            snapshot: .init(source: id, witness: witness, interpretation: format,
                accessGeneration: supplemental ? snapshot.mutationGeneration : nil),
            supplemental: supplemental, observation: observation)
        try session.register(input)
        return input
    }

    @concurrent
    nonisolated private func checkPlaybackInputs(_ inputs: [PlaybackVerification.Input],
                                                  session: PlaybackVerification, polling: Bool = false) async throws {
        try Task.checkCancellation()
        guard !inputs.isEmpty else { return }
        guard let store = accessStore as? any DeviceAccessSnapshotStore else { throw MixerFailure.staleDependencies }
        let keys = Set(inputs.map(\.access.record.key))
        func checkLedger() async throws {
            let start = ContinuousClock.now
            let current = try await store.snapshots(for: keys)
            session.startup.checked(.ledger, since: start)
            for input in inputs where current[input.access.record.key] != input.access {
                throw AuditionSourceFailure(source: input.snapshot.source, reason: "Source access changed during playback.")
            }
        }
        try await checkLedger()
        let checks = polling ? inputs.filter { $0.observation == nil } : inputs
        if checks.isEmpty { return }
        for input in checks {
            try Task.checkCancellation()
            let start = ContinuousClock.now
            do {
                _ = try await pipeline.decoder.checkPlaybackIdentity(input.location, matching: input.snapshot.witness)
            } catch {
                try Task.checkCancellation()
                throw AuditionSourceFailure(source: input.snapshot.source, reason: error.localizedDescription)
            }
            session.startup.checked(.identity, since: start)
        }
        try await checkLedger()
        try Task.checkCancellation()
    }

    private func checkPlaybackMap(model: ShowDocumentModel, episode: EpisodeID,
                                  session: PlaybackVerification) async throws {
        let start = ContinuousClock.now
        _ = try await pipeline.verifiedAcceptedMap(model: model, episode: episode)
        session.startup.checked(.map, since: start)
    }

    func validateSourceAudition(
        model: ShowDocumentModel, episode episodeID: EpisodeID, sources requested: [SourceID],
        timebase: AuditionTimebase, session: PlaybackVerification, verification: PlaybackVerification.Level
    ) async throws {
        guard let episode = model.episode(episodeID) else { throw AlignmentAcceptanceError.episodeNotFound(episodeID) }
        let inputs = try requested.map { id in
            guard let input = session.input(id) else { throw MixerFailure.staleDependencies }
            return input
        }
        try await checkPlaybackInputs(inputs, session: session, polling: verification == .poll)
        if timebase == .acceptedTimeline {
            try await checkPlaybackMap(model: model, episode: episodeID, session: session)
        }
        guard verification == .full else { return }
        let sources = try await resolveSources(episode.sources)
        if timebase == .acceptedTimeline {
            try await pipeline.activate(model: model, episode: episodeID)
            _ = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        }
        for source in requested {
            try Task.checkCancellation()
            do {
                let admission = try await waveformSource(source, sources: sources)
                let format = try await AlignedAuditionWindowReader.inspectFormat(
                    sourceURL: admission.url, source: source, matching: admission.witness, decoder: pipeline.decoder)
                guard let input = session.input(source), admission.url == input.location,
                      input.snapshot.witness == admission.witness, input.snapshot.interpretation == format else {
                    throw MixerFailure.staleDependencies
                }
                try await reverify(admission)
            } catch {
                try Task.checkCancellation()
                throw AuditionSourceFailure(source: source, reason: error.localizedDescription)
            }
        }
        try await checkPlaybackInputs(inputs, session: session, polling: true)
    }

    func sourceAuditions(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        sources requested: [SourceID], outputFrames: Range<Int64>, applyingCuts: Bool = true,
        revealingCut: UUID? = nil, decodedChannels: [SourceID: Int] = [:],
        applyingInputGain: Bool = true,
        timebase: AuditionTimebase = .acceptedTimeline,
        presentation: AudioTimelineProjection? = nil, session: PlaybackVerification? = nil
    ) async throws -> [SourceID: AuditionClip] {
        guard let episode = model.episode(episodeID) else { throw AlignmentAcceptanceError.episodeNotFound(episodeID) }
        guard !requested.isEmpty, Set(requested).count == requested.count else {
            throw WaveformWindowError.invalidSamples
        }
        let references = requested.map { ChannelReference(sourceID: $0,
            statedChannel: decodedChannels[$0] ?? episode.statedChannel(of: $0)) }
        let clips = try await dialogueClips(model: model, episode: episode, references: references,
            outputFrames: outputFrames, applyingCuts: applyingCuts, revealingCut: revealingCut,
            applyingInputGain: applyingInputGain, timebase: timebase, presentation: presentation, session: session)
        return Dictionary(uniqueKeysWithValues: clips.map { ($0.key.sourceID, $0.value) })
    }

    private func dialogueClips(
        model: ShowDocumentModel, episode: Episode, references: [ChannelReference], outputFrames: Range<Int64>,
        applyingCuts: Bool, revealingCut: UUID? = nil, applyingInputGain: Bool,
        timebase: AuditionTimebase = .acceptedTimeline, presentation: AudioTimelineProjection? = nil,
        session: PlaybackVerification?, frozenSources: [MixerSourceSnapshot] = [],
        productionSegments: [AudioTimelineProjection.Segment]? = nil
    ) async throws -> [ChannelReference: AuditionClip] {
        let episodeID = episode.id
        let groups = Dictionary(grouping: references, by: \.sourceID)
        let requested = references.map(\.sourceID)
        guard !outputFrames.isEmpty,
              outputFrames.lowerBound >= -ManualEpisodeCut.frameLimit,
              outputFrames.upperBound <= ManualEpisodeCut.frameLimit,
              outputFrames.count <= Int(Double(AlignedAuditionWindowReader.outputRate)
                * AlignedAuditionWindowReader.maximumDurationSeconds) else {
            throw WaveformWindowError.invalidWindow
        }
        guard timebase != .sourceTime || !applyingCuts else { throw WaveformWindowError.invalidWindow }
        let alignedRanges = applyingCuts
            ? try episode.manualCutTimeline(revealing: revealingCut).alignedRanges(forEditedFrames: outputFrames)
            : [outputFrames]
        var cursor = outputFrames.lowerBound
        let segments = productionSegments ?? presentation?.alignedSegments(forDisplayFrames: outputFrames) ?? alignedRanges.map { range in
            let displayed = cursor..<(cursor + Int64(range.count))
            cursor = displayed.upperBound
            return AudioTimelineProjection.Segment(aligned: range, displayed: displayed)
        }
        let needsResolution = session == nil || requested.contains { session?.input($0) == nil }
        let resolutionStart = ContinuousClock.now
        let sources = needsResolution ? try await resolveSources(episode.sources, session: session) : []
        if needsResolution { session?.startup.checked(.resolution, since: resolutionStart) }
        let map: AlignedTimelineMap?
        if timebase == .acceptedTimeline {
            if needsResolution { try await pipeline.activate(model: model, episode: episodeID) }
            map = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        } else {
            map = nil
        }
        let revision = episode.alignment?.acceptedRevision.map {
            MapRevisionReference(episode: episodeID, revision: $0)
        }
        var clips: [ChannelReference: AuditionClip] = [:]
        var admissions: [WaveformSourceAdmission] = []
        var liveInputs: [PlaybackVerification.Input] = []
        let media = session != nil && timebase == .acceptedTimeline ? EpisodeMediaInputs(episode) : nil
        var seen: Set<SourceID> = []
        for source in requested where seen.insert(source).inserted {
            try Task.checkCancellation()
            do {
                let admission: WaveformSourceAdmission
                let interpretation: FormatInterpretation
                if let session {
                    let input = try await playbackInput(source, episode: episode, sources: sources, session: session)
                    try await checkPlaybackInputs([input], session: session)
                    liveInputs.append(input)
                    admission = .init(key: input.access.record.key, record: input.access.record,
                                      url: input.location, witness: input.snapshot.witness)
                    interpretation = input.snapshot.interpretation
                } else {
                    admission = try await waveformSource(source, sources: sources)
                    interpretation = try await AlignedAuditionWindowReader.inspectFormat(
                        sourceURL: admission.url, source: source, matching: admission.witness, decoder: pipeline.decoder)
                    admissions.append(admission)
                }
                if !frozenSources.isEmpty {
                    guard frozenSources.contains(MixerSourceSnapshot(
                        source: source, witness: admission.witness, interpretation: interpretation
                    )) else { throw MixerFailure.staleDependencies }
                }
                guard let routes = groups[source] else { throw MixerFailure.unresolvedChannel(source) }
                let channels = try routes.map { reference in
                    guard let channel = reference.resolvedChannel(channelCount: interpretation.channelCount) else {
                        throw MixerFailure.unresolvedChannel(source)
                    }
                    return channel
                }
                let readStart = ContinuousClock.now
                let pieces = try await dialoguePieces(model: model, episode: episode, admission: admission,
                    format: interpretation, channels: channels, ranges: segments.map(\.aligned), map: map,
                    revision: revision, media: media, session: session)
                session?.startup.checked(.dialogue, since: readStart)
                for (reference, channel) in zip(routes, channels) {
                    let mutes = timebase == .sourceTime ? [] : episode.speakerMuteRegions(
                        for: source, channel: channel, channelCount: interpretation.channelCount)
                    var samples = segments.count == 1 && segments.first?.displayed == outputFrames
                        ? [] : [Float](repeating: 0, count: outputFrames.count)
                    guard let channelPieces = pieces[channel], channelPieces.count == segments.count else {
                        throw WaveformWindowError.invalidSamples
                    }
                    for (segment, piece) in zip(segments, channelPieces) {
                        try Task.checkCancellation()
                        guard segment.displayed.lowerBound >= outputFrames.lowerBound,
                              segment.displayed.upperBound <= outputFrames.upperBound,
                              segment.displayed.count == segment.aligned.count,
                              piece.count == segment.aligned.count else { throw WaveformWindowError.invalidWindow }
                        var decoded = piece
                        Self.applySpeakerMutes(mutes, to: &decoded, frames: segment.aligned)
                        if segment.displayed == outputFrames { samples = decoded }
                        else {
                            let offset = Int(segment.displayed.lowerBound - outputFrames.lowerBound)
                            samples.replaceSubrange(offset..<(offset + decoded.count), with: decoded)
                        }
                    }
                    if applyingInputGain {
                        let gainDB = episode.mix?.inputGainDB(for: source, channel: channel) ?? 0
                        if gainDB != 0 {
                            let gain = Float(pow(10, gainDB / 20))
                            samples = samples.map { $0 * gain }
                        }
                        guard samples.allSatisfy(\.isFinite) else { throw MixerFailure.nonfinitePCM }
                    }
                    clips[reference] = AuditionClip(sampleRate: Double(AlignedAuditionWindowReader.outputRate),
                        samples: samples, sourceChannel: channel, sourceChannelCount: interpretation.channelCount)
                }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                throw AuditionSourceFailure(
                    source: source, reason: error is LocalizedError ? error.localizedDescription : String(describing: error)
                )
            }
        }
        if let session, productionSegments == nil { try await checkPlaybackInputs(liveInputs, session: session) }
        for admission in admissions {
            do { try await reverify(admission) }
            catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                throw AuditionSourceFailure(
                    source: admission.key.sourceID,
                    reason: error is LocalizedError ? error.localizedDescription : String(describing: error)
                )
            }
        }
        if timebase == .acceptedTimeline {
            _ = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        }
        try Task.checkCancellation()
        return clips
    }

    private func dialoguePieces(
        model: ShowDocumentModel, episode: Episode, admission: WaveformSourceAdmission,
        format: FormatInterpretation, channels: [Int], ranges: [Range<Int64>], map: AlignedTimelineMap?,
        revision: MapRevisionReference?, media: EpisodeMediaInputs?, session: PlaybackVerification?
    ) async throws -> [Int: [[Float]]] {
        let source = admission.key.sourceID
        guard Set(channels).count == channels.count else { throw WaveformWindowError.invalidSamples }
        var result = Dictionary(uniqueKeysWithValues: channels.map { ($0, [[Float]]()) })
        guard !ranges.isEmpty else { return result }
        guard let record = episode.source(source) else { throw DecodeFailure.notFound }
        guard let map else {
            let original = try Self.sourceTimeMap(record: record, interpretation: format)
            for channel in channels {
                for range in ranges {
                    let piece = try await AlignedAuditionWindowReader.readWindow(sourceURL: admission.url,
                        source: source, matching: admission.witness, decoder: pipeline.decoder, groupMap: original,
                        decodedChannel: channel, outputFrames: range)
                    result[channel, default: []].append(piece)
                }
            }
            return result
        }
        var keys: [Int: PlaybackDialogueCache.Key] = [:]
        if let media, let input = session?.input(source), let generation = input.access.mutationGeneration {
            for channel in channels {
                keys[channel] = .init(source: input.snapshot, generation: generation, channel: channel, media: media)
            }
        }
        var missing: [Range<Int64>] = []
        var indexes: [Int] = []
        for (index, range) in ranges.enumerated() {
            try Task.checkCancellation()
            let cached = channels.compactMap { channel in
                keys[channel].flatMap { playbackDialogue.samples(for: range, key: $0) }
            }
            if cached.count == channels.count {
                for (channel, piece) in zip(channels, cached) { result[channel, default: []].append(piece) }
                session?.startup.reusedDialogue(range.count * channels.count)
            } else {
                missing.append(range)
                indexes.append(index)
                for channel in channels { result[channel, default: []].append([]) }
            }
        }
        guard !missing.isEmpty else { return result }
        let adaptive = episode.alignment?.acceptedMap?.sourceCorrections?.contains { $0.source == source } == true
        let affine: [Int: [[Float]]]
        if adaptive {
            affine = [:]
        } else {
            guard let revision, let group = map.groups.first(where: { $0.group == record.placement.recorderGroupID })
            else { throw WaveformWindowError.mapDoesNotMatchSource }
            affine = try await AlignedAuditionWindowReader.readFlattenedWindows(sourceURL: admission.url,
                source: source, matching: admission.witness, decoder: pipeline.decoder, groupMap: group,
                decodedChannels: channels, ranges: missing, cache: auditionPCM, revision: revision)
        }
        for (offset, range) in missing.enumerated() {
            try Task.checkCancellation()
            let corrected = adaptive ? try await pipeline.adaptiveAudioWindow(model: model, episode: episode.id,
                source: source, sourceURL: admission.url, matching: admission.witness, outputFrames: range) : []
            for channel in channels {
                let piece: [Float]
                if adaptive, corrected.indices.contains(channel) { piece = corrected[channel] }
                else if let parts = affine[channel], parts.indices.contains(offset) { piece = parts[offset] }
                else { throw WaveformWindowError.invalidSamples }
                guard piece.count == range.count else { throw WaveformWindowError.invalidSamples }
                if let key = keys[channel] { playbackDialogue.insert(piece, frames: range, key: key) }
                result[channel]?[indexes[offset]] = piece
            }
        }
        return result
    }

    /// Ephemeral renderer coordinates only; never persisted, activated, or supplied to production mixing.
    private static func sourceTimeMap(
        record: SourceRecord, interpretation: FormatInterpretation
    ) throws -> GroupTimeMap {
        guard let group = record.placement.recorderGroupID, let epoch = record.placement.epochID else {
            throw WaveformWindowError.mapDoesNotMatchSource
        }
        let rate = try NominalRate(Int64(interpretation.sourceSampleRate))
        let frames = interpretation.frames.validFrames
        let occurrence = try SourceOccurrence(id: alignmentOccurrenceID(for: record.id), source: record.id,
            nominalRate: rate, frameCount: frames)
        let reference = TimelineReference(group: group, epoch: epoch, occurrence: occurrence.id)
        let end = try ExactRational(numerator: Int128(frames), denominator: Int128(interpretation.sourceSampleRate))
        return try GroupTimeMap(group: group, reference: reference, epochs: [
            EpochClockMap(epoch: epoch, mapping: .mapped(segments: [
                try AffineClockSegment(groupClockStart: .zero, groupClockEnd: end,
                    rateRatio: .one, alignedOffset: .zero)
            ], provenance: .timelineReference))
        ], placements: [
            OccurrencePlacement(occurrence: occurrence, spans: [
                EpochSpan(startFrame: 0, endFrame: frames, epoch: epoch, groupClockOffset: .zero)
            ])
        ])
    }

    struct PlaybackProgram: Sendable {
        let production: EpisodeProductionProjection
        let session: PlaybackVerification?
        private let inputs: EpisodeProcessingInputs

        fileprivate init(episode: Episode, composition: ProgramComposition, session: PlaybackVerification?) throws {
            self.session = session
            production = try EpisodeProductionProjection(episode: episode, composition: composition)
            inputs = EpisodeProcessingInputs(episode)
        }

        func validate(_ episode: Episode) throws {
            guard inputs.hasSameProgramInputs(as: EpisodeProcessingInputs(episode)) else {
                throw MixerFailure.staleDependencies
            }
        }
    }

    func playbackProgram(model: ShowDocumentModel, episode id: EpisodeID,
                         session: PlaybackVerification? = nil) async throws -> PlaybackProgram {
        guard let episode = model.episode(id) else { throw MixerFailure.staleDependencies }
        let composition = try await programComposition(model: model, episode: id, session: session)
        return try PlaybackProgram(episode: episode, composition: composition, session: session)
    }

    func programComposition(model: ShowDocumentModel, episode episodeID: EpisodeID,
                            session: PlaybackVerification? = nil) async throws -> ProgramComposition {
        guard let episode = model.episode(episodeID) else { throw MixerFailure.staleDependencies }
        #if DEBUG
        programCompositionCount += 1
        #endif
        var coverage: Range<Int64>?
        if episode.alignment?.acceptedMap != nil {
            let start = ContinuousClock.now
            _ = try await resolveSources(episode.sources, session: session)
            session?.startup.checked(.resolution, since: start)
            try await pipeline.activate(model: model, episode: episodeID)
            let map = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
            var ranges: [Range<Int64>] = []
            for group in map.groups {
                for placement in group.placements {
                    for span in placement.spans {
                        guard let epoch = group.epochs.first(where: { $0.epoch == span.epoch }),
                              case .mapped(let segments, _) = epoch.mapping else { continue }
                        let rate = placement.occurrence.nominalRate.framesPerSecond
                        let first = try ExactRational(span.startFrame, rate).adding(span.groupClockOffset)
                        let end = try ExactRational(span.endFrame, rate).adding(span.groupClockOffset)
                        for segment in segments {
                            let lo = max(first, segment.groupClockStart), hi = min(end, segment.groupClockEnd)
                            guard lo < hi else { continue }
                            let start = try lo.multiplied(by: segment.rateRatio).adding(segment.alignedOffset)
                                .multiplied(by: ExactRational(AudioArrangement.frameRate)).ceil()
                            let last = try hi.multiplied(by: segment.rateRatio).adding(segment.alignedOffset)
                                .multiplied(by: ExactRational(AudioArrangement.frameRate)).ceil()
                            guard let a = Int64(exactly: start), let b = Int64(exactly: last), a < b else {
                                throw MixerFailure.invalidRecipe("invalid accepted dialogue extent")
                            }
                            ranges.append(a..<b)
                        }
                    }
                }
            }
            for correction in episode.alignment?.acceptedMap?.sourceCorrections ?? [] {
                for segment in correction.segments {
                    let a = Int64(ceil(segment.alignedStart * 48_000))
                    let b = Int64(ceil(segment.alignedEnd * 48_000))
                    if a < b { ranges.append(a..<b) }
                }
            }
            guard let start = ranges.map(\.lowerBound).min(), let end = ranges.map(\.upperBound).max() else {
                throw MixerFailure.invalidRecipe("accepted timing has no complete dialogue extent")
            }
            coverage = start..<end
        } else if !episode.speakerAssignments.isEmpty {
            throw MixerFailure.invalidRecipe("dialogue production requires verified accepted timing")
        }
        return try ProgramTimeline(episode: episode, dialogueFrames: coverage).composition()
    }

    func mixerRecipe(
        model: ShowDocumentModel, episode episodeID: EpisodeID, programFrames: Range<Int64>,
        policy: MixerRenderPolicy = .init(), program: PlaybackProgram? = nil
    ) async throws -> MixerRecipe {
        guard let episode = model.episode(episodeID) else { throw MixerFailure.staleDependencies }
        let composition: ProgramComposition
        if let program {
            try program.validate(episode)
            composition = program.production.composition
        } else {
            composition = try await programComposition(model: model, episode: episodeID)
        }
        let resolved: [AlignmentSource]
        if let session = program?.session {
            resolved = session.recordings
        } else {
            resolved = try await resolveSources(episode.sources)
        }
        if program != nil, episode.alignment?.acceptedMap != nil {
            _ = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        }
        var snapshots: [MixerSourceSnapshot] = []
        for assignment in episode.speakerAssignments {
            guard assignment.primaryConfirmation == .userConfirmed, let primary = assignment.primary else {
                throw MixerFailure.unconfirmedPrimary(assignment.speakerID)
            }
            if snapshots.contains(where: { $0.source == primary.sourceID }) { continue }
            if let session = program?.session {
                snapshots.append(try await playbackInput(primary.sourceID, episode: episode,
                    sources: resolved, session: session).snapshot)
                continue
            }
            let admission = try await waveformSource(primary.sourceID, sources: resolved)
            let interpretation = try await AlignedAuditionWindowReader.inspectFormat(
                sourceURL: admission.url, source: primary.sourceID, matching: admission.witness, decoder: pipeline.decoder)
            try await reverify(admission)
            snapshots.append(.init(source: primary.sourceID, witness: admission.witness, interpretation: interpretation))
        }
        for id in Set(composition.clips.map(\.clip.source)).sorted(by: { $0.description < $1.description }) {
            if let session = program?.session {
                snapshots.append(try await playbackInput(id, episode: episode, sources: resolved,
                    session: session, supplemental: true).snapshot)
                continue
            }
            let admitted = try await supplementalAdmission(id, episode: episode)
            let admission = admitted.read
            let interpretation = try await AlignedAuditionWindowReader.inspectFormat(
                sourceURL: admission.location, source: id, matching: admission.witness, decoder: pipeline.decoder)
            try await admission.validateCurrentAccess()
            snapshots.append(.init(source: id, witness: admission.witness, interpretation: interpretation,
                                   accessGeneration: admitted.generation))
        }
        if episode.alignment?.acceptedMap != nil {
            _ = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        }
        let recipe = try MixerRecipe(episode: episode, sources: snapshots, programFrames: programFrames,
                                     policy: policy, composition: composition)
        #if DEBUG
        productionRecipeConstructionCount += 1
        #endif
        return recipe
    }

    private struct SupplementalAdmission: Sendable {
        let read: SourceReadAdmission
        let generation: DeviceAccessGeneration?
    }

    /// Both pending imports and canonical supplemental references enter the same witnessed decoder
    /// and runtime-owned native preparation cache. The supplied validator remains the authority.
    func qualifyAudioImport(
        _ admission: SourceReadAdmission,
        progress: @escaping @Sendable (Double) async throws -> Void
    ) async throws -> QualifiedAudioImport {
        try await admission.validateCurrentAccess()
        try await productionRetirements.wait()
        try Task.checkCancellation()
        let format = try await AlignedAuditionWindowReader.inspectFormat(sourceURL: admission.location,
            source: admission.source, matching: admission.witness, decoder: pipeline.decoder)
        try await admission.validateCurrentAccess()
        let asset = AudioAsset(source: admission.source, frameCount: format.frames.validFrames,
                               sampleRate: format.sourceSampleRate, channelCount: format.channelCount)
        guard asset.isValid else { throw NativeSourcePreparationFailure.invalidRange }
        let prepared = try await nativeSources.prepare(admission, expectedFormat: format) { done, total in
            try await progress(0.8 * Double(done) / Double(max(1, total)))
        }
        if let waveform = audioAssetWaveforms[asset.source], waveform.witness == admission.witness {
            try await progress(1)
            return .init(asset: asset, waveform: waveform)
        }
        let binFrames = max(Int64(1), (asset.frameCount + 65_535) / 65_536)
        var bins: [WaveformBin] = []
        var channelBins = [[WaveformBin]](repeating: [], count: asset.channelCount)
        var channelLows = [Float](repeating: .infinity, count: asset.channelCount)
        var channelHighs = [Float](repeating: -.infinity, count: asset.channelCount)
        var channelPeaks = [Float](repeating: 0, count: asset.channelCount)
        var first: Int64 = 0, binStart: Int64 = 0
        var low = Float.infinity, high = -Float.infinity
        var peak: Float = 0
        while first < asset.frameCount {
            try Task.checkCancellation()
            let end = min(asset.frameCount, first + 65_536)
            let window = try await nativeSources.readWindow(first..<end, from: prepared, admission: admission)
            let count = Int(end - first)
            for frame in 0..<count {
                for channel in 0..<asset.channelCount {
                    let value = window.samples[channel * count + frame]
                    guard value.isFinite else { throw WaveformWindowError.invalidSamples }
                    low = min(low, value); high = max(high, value); peak = max(peak, abs(value))
                    channelLows[channel] = min(channelLows[channel], value)
                    channelHighs[channel] = max(channelHighs[channel], value)
                    channelPeaks[channel] = max(channelPeaks[channel], abs(value))
                }
                let position = first + Int64(frame) + 1
                if position - binStart == binFrames || position == asset.frameCount {
                    bins.append(.init(firstFrame: binStart, endFrame: position, minimum: low, maximum: high))
                    for channel in 0..<asset.channelCount {
                        channelBins[channel].append(.init(firstFrame: binStart, endFrame: position,
                            minimum: channelLows[channel], maximum: channelHighs[channel]))
                        channelLows[channel] = .infinity; channelHighs[channel] = -.infinity
                    }
                    binStart = position; low = .infinity; high = -.infinity
                }
            }
            first = end
            try await progress(0.8 + 0.2 * Double(first) / Double(asset.frameCount))
        }
        try await admission.validateCurrentAccess()
        try Task.checkCancellation()
        let waveform = AudioAssetWaveform(envelope: .init(source: asset.source, sampleRate: asset.sampleRate,
            channelCount: asset.channelCount, totalFrames: asset.frameCount, bins: bins),
            witness: admission.witness, displayGain: peak > 0 ? 1 / Double(peak) : 1,
            channelBins: channelBins, channelPeaks: channelPeaks)
        audioAssetWaveforms[asset.source] = waveform
        return .init(asset: asset, waveform: waveform)
    }

    func audioAssetWaveform(
        _ asset: AudioAsset, model: ShowDocumentModel, episode episodeID: EpisodeID,
        progress: @escaping @Sendable (Double) async throws -> Void
    ) async throws -> AudioAssetWaveform {
        guard let episode = model.episode(episodeID),
              episode.audioArrangement?.assets.contains(asset) == true else { throw MixerFailure.staleDependencies }
        let admission = try await supplementalAdmission(asset.source, episode: episode)
        let qualified = try await qualifyAudioImport(admission.read, progress: progress)
        guard qualified.asset == asset else { throw NativeSourcePreparationFailure.formatMismatch }
        return qualified.waveform
    }

    @concurrent
    nonisolated private func supplementalAdmission(_ id: SourceID, episode: Episode) async throws -> SupplementalAdmission {
        guard episode.source(id)?.purpose == .supplementalAudio else { throw MixerFailure.staleDependencies }
        guard let store = accessStore as? any DeviceAccessSnapshotStore else {
            throw NativeSourcePreparationFailure.notAuthorized
        }
        let key = DeviceAccessKey(showID: showID, sourceID: id)
        let record = try await sourceAccess.record(for: key)
        let evaluation = SourceAvailabilityEvaluator(context: access).evaluate(
            key: key, record: record, setting: .on, supplementalAudio: true)
        if let refreshed = evaluation.refreshedRecord { try await sourceAccess.refresh(refreshed) }
        guard let url = evaluation.resolvedURL, evaluation.observation.access == .granted,
              evaluation.observation.identity == .matchesRecorded,
              evaluation.observation.residency == .local,
              let snapshot = try await store.snapshot(for: key),
              let fingerprint = snapshot.record.recordedIdentity?.fingerprint else {
            throw NativeSourcePreparationFailure.notAuthorized
        }
        let witness = try await pipeline.decoder.captureRawIdentity(url, matching: fingerprint, supplementalAudio: true)
        guard let recorded = snapshot.record.recordedIdentity?.rawWitness,
              recorded.matchesSupplementalOriginal(witness) else {
            throw NativeSourcePreparationFailure.notAuthorized
        }
        let admitted = WaveformSourceAdmission(key: key, record: snapshot.record, url: url, witness: witness)
        try await validateSourceAccess(admitted, snapshot: snapshot, supplementalAudio: true)
        let read = SourceReadAdmission(source: id, location: url, witness: witness,
            authorization: .explicitUserRequest(for: id), availability: .on) { [weak self] in
                guard let self else { throw MixerFailure.staleDependencies }
                try await self.validateSourceAccess(admitted, snapshot: snapshot, supplementalAudio: true)
            }
        return .init(read: read, generation: snapshot.mutationGeneration)
    }

    @concurrent
    nonisolated private func validateSourceAccess(_ admission: WaveformSourceAdmission, snapshot: DeviceAccessSnapshot,
                                                   supplementalAudio: Bool = false) async throws {
        guard let store = accessStore as? any DeviceAccessSnapshotStore,
              try await store.snapshot(for: admission.key) == snapshot else {
            throw NativeSourcePreparationFailure.notAuthorized
        }
        try await reverify(admission, supplementalAudio: supplementalAudio)
        guard try await store.snapshot(for: admission.key) == snapshot else {
            throw NativeSourcePreparationFailure.notAuthorized
        }
        let evaluation = SourceAvailabilityEvaluator(context: access).evaluate(
            key: admission.key, record: admission.record, setting: .on, supplementalAudio: supplementalAudio)
        guard evaluation.resolvedURL == admission.url, evaluation.observation.access == .granted,
              evaluation.observation.identity == .matchesRecorded,
              supplementalAudio || evaluation.observation.location == .present,
              evaluation.observation.residency == .local else {
            throw NativeSourcePreparationFailure.notAuthorized
        }
        try await reverify(admission, supplementalAudio: supplementalAudio)
        guard try await store.snapshot(for: admission.key) == snapshot else {
            throw NativeSourcePreparationFailure.notAuthorized
        }
    }

    func prefetchProductionStart(recipe: MixerRecipe, model: ShowDocumentModel, startFrame: Int64?,
                                 cache: ProductionPlaybackPCMCache, session: PlaybackVerification?) async throws {
        guard let session, let startFrame, recipe.programFrames.contains(startFrame),
              !recipe.master.inserts.isEmpty || recipe.routes.contains(where: { !$0.strip.inserts.isEmpty })
                || recipe.audioTracks.contains(where: { !$0.strip.inserts.isEmpty })
        else { return }
        let start = ContinuousClock.now
        let preroll = Int64(recipe.policy.prerollFrames)
        let bounds = (recipe.programFrames.lowerBound - preroll)..<recipe.programFrames.upperBound
        let frames = (startFrame - preroll)..<min(bounds.upperBound, startFrame - preroll + Int64(MixerLiveTiming.sourceWindowFrames))
        #if DEBUG
        try await productionPrefetchHook?()
        #endif
        if recipe.audioTracks.isEmpty {
            try await cache.bind(to: session, recipe: recipe)
            _ = try await cache.window(frames, startup: nil) { [self] frames in
                try await productionPCM(recipe: recipe, model: model, frames: frames, session: session)
            }
        } else {
            let channels = try await productionDialogue(recipe: recipe, model: model, frames: frames, session: session)
            try await checkProductionSession(recipe: recipe, model: model, session: session)
            session.savePrefetch(.init(frames: frames, channels: channels))
        }
        session.startup.record(.prefetch, since: start)
    }

    func productionPCM(recipe: MixerRecipe, model: ShowDocumentModel, frames: Range<Int64>,
                       consumer: SupplementalClipConsumer? = nil,
                       session: PlaybackVerification? = nil) async throws -> MixerPCMWindow {
        guard !frames.isEmpty, frames.count <= MixerRecipe.maximumWindowFrames,
              frames.lowerBound >= recipe.programFrames.lowerBound - Int64(recipe.policy.prerollFrames),
              frames.upperBound <= recipe.programFrames.upperBound else { throw MixerFailure.incompletePCM }
        guard let episode = model.episode(recipe.episode), EpisodeProcessingInputs(episode) == recipe.dependencies else {
            throw MixerFailure.staleDependencies
        }
        let channels: [ChannelReference: [Float]]
        let tracks: [AudioTrackID: [[Float]]]
        if let session, let consumer, !recipe.audioTracks.isEmpty {
            guard consumer.recipe == recipe else { throw MixerFailure.staleDependencies }
            async let audio = consumer.read(frames)
            channels = try await productionDialogue(recipe: recipe, model: model, frames: frames, session: session)
            tracks = try await audio
        } else {
            channels = try await productionDialogue(recipe: recipe, model: model, frames: frames, session: session)
            if let consumer {
                guard consumer.recipe == recipe else { throw MixerFailure.staleDependencies }
                tracks = try await consumer.read(frames)
            } else if recipe.audioTracks.isEmpty {
                tracks = [:]
            } else {
                let scheduler = try await productionScheduler(recipe: recipe, model: model)
                tracks = try await scheduler.read(frames)
            }
        }
        if let session {
            try await checkProductionSession(recipe: recipe, model: model, session: session)
        } else {
            try await verifyProductionSources(recipe: recipe, model: model)
        }
        return MixerPCMWindow(frames: frames, channels: channels, audioTracks: tracks)
    }

    private func productionDialogue(recipe: MixerRecipe, model: ShowDocumentModel, frames: Range<Int64>,
                                    session: PlaybackVerification?) async throws -> [ChannelReference: [Float]] {
        guard let composition = recipe.composition, let episode = model.episode(recipe.episode) else {
            throw MixerFailure.staleDependencies
        }
        if let prefetched = session?.takePrefetch(frames) { return prefetched.channels }
        guard !recipe.routes.isEmpty else { return [:] }
        let segments = try composition.timeline.segments(in: frames).compactMap { segment -> AudioTimelineProjection.Segment? in
            guard case .dialogue(let span) = segment else { return nil }
            return .init(aligned: span.originalFrames, displayed: span.programFrames)
        }
        guard !segments.isEmpty else {
            let silence = [Float](repeating: 0, count: frames.count)
            return Dictionary(uniqueKeysWithValues: recipe.routes.map { ($0.reference, silence) })
        }
        let clips = try await dialogueClips(model: model, episode: episode, references: recipe.routes.map(\.reference),
            outputFrames: frames, applyingCuts: false, applyingInputGain: false, session: session,
            frozenSources: recipe.routes.map(\.source), productionSegments: segments)
        return clips.mapValues(\.samples)
    }

    private func productionScheduler(recipe: MixerRecipe, model: ShowDocumentModel) async throws -> SupplementalClipScheduler {
        try await productionRetirements.wait()
        guard let episode = model.episode(recipe.episode), EpisodeProcessingInputs(episode) == recipe.dependencies else {
            throw MixerFailure.staleDependencies
        }
        if supplementalSchedulers[recipe.episode]?.recipe != recipe {
            var admissions: [SourceID: SourceReadAdmission] = [:]
            for snapshot in recipe.audioSources {
                let admission = try await supplementalAdmission(snapshot.source, episode: episode)
                guard admission.generation == snapshot.accessGeneration else { throw MixerFailure.staleDependencies }
                admissions[snapshot.source] = admission.read
            }
            let scheduler = try await SupplementalClipScheduler(recipe: recipe, preparation: nativeSources,
                                                               admissions: admissions)
            try Task.checkCancellation()
            supplementalSchedulers[recipe.episode] = scheduler
        }
        guard let scheduler = supplementalSchedulers[recipe.episode], scheduler.recipe == recipe else {
            throw MixerFailure.staleDependencies
        }
        return scheduler
    }

    func withProductionConsumer<Value: Sendable>(
        recipe: MixerRecipe, model: ShowDocumentModel,
        session: PlaybackVerification? = nil,
        operation: @Sendable (SupplementalClipConsumer) async throws -> Value
    ) async throws -> Value {
        if let session {
            guard let episode = model.episode(recipe.episode), EpisodeProcessingInputs(episode) == recipe.dependencies
            else { throw MixerFailure.staleDependencies }
            try await productionRetirements.wait()
            for route in recipe.routes {
                let input = try await playbackInput(route.source.source, episode: episode,
                    sources: session.recordings, session: session)
                guard input.snapshot == route.source else { throw MixerFailure.staleDependencies }
            }
            var admissions: [SourceID: SourceReadAdmission] = [:]
            for snapshot in recipe.audioSources {
                let input = try await playbackInput(snapshot.source, episode: episode,
                    sources: [], session: session, supplemental: true)
                guard input.snapshot == snapshot else { throw MixerFailure.staleDependencies }
                admissions[snapshot.source] = .init(source: snapshot.source, location: input.location,
                    witness: snapshot.witness, authorization: .explicitUserRequest(for: snapshot.source),
                    availability: .on) { [weak self] in
                        guard let self else { throw MixerFailure.staleDependencies }
                        try await self.checkPlaybackInputs([input], session: session)
                    }
            }
            let started = ContinuousClock.now
            return try await SupplementalClipScheduler.withPreparedConsumer(recipe: recipe,
                preparation: nativeSources, admissions: admissions) { consumer in
                    session.startup.checked(.supplemental, since: started)
                    return try await operation(consumer)
                }
        }
        let scheduler = try await productionScheduler(recipe: recipe, model: model)
        return try await scheduler.withConsumer(operation)
    }

    private func checkProductionSession(recipe: MixerRecipe, model: ShowDocumentModel,
                                        session: PlaybackVerification, polling: Bool = false) async throws {
        var seen: Set<SourceID> = []
        let inputs = try (recipe.routes.map(\.source) + recipe.audioSources).compactMap { snapshot -> PlaybackVerification.Input? in
            guard seen.insert(snapshot.source).inserted else { return nil }
            guard let input = session.input(snapshot.source), snapshot == input.snapshot else {
                throw MixerFailure.staleDependencies
            }
            return input
        }
        try await checkPlaybackInputs(inputs, session: session, polling: polling)
        if model.episode(recipe.episode)?.alignment?.acceptedMap != nil {
            try await checkPlaybackMap(model: model, episode: recipe.episode, session: session)
        }
    }

    func validateProduction(recipe: MixerRecipe, model: ShowDocumentModel,
                            session: PlaybackVerification? = nil, verification: PlaybackVerification.Level = .full) async throws {
        #if DEBUG
        if let productionValidationHook { try await productionValidationHook() }
        #endif
        if let session {
            try await checkProductionSession(recipe: recipe, model: model, session: session, polling: verification == .poll)
            guard verification == .full else { return }
        }
        try await verifyProductionSources(recipe: recipe, model: model)
        if let session {
            try await checkProductionSession(recipe: recipe, model: model, session: session, polling: true)
        }
    }

    func productionAccessRevision() async throws -> DeviceAccessRevision {
        guard let store = accessStore as? any DeviceAccessRevisionStore else {
            throw NativeSourcePreparationFailure.notAuthorized
        }
        return try await store.mutationRevision()
    }

    func productionAccessSnapshots(recipe: MixerRecipe, showID: ShowID) async throws -> [DeviceAccessSnapshot] {
        guard let store = accessStore as? any DeviceAccessSnapshotStore else {
            throw NativeSourcePreparationFailure.notAuthorized
        }
        let keys = Set((recipe.routes.map(\.source.source) + recipe.audioSources.map(\.source)).map {
            DeviceAccessKey(showID: showID, sourceID: $0)
        }).sorted { $0.description < $1.description }
        var snapshots: [DeviceAccessSnapshot] = []
        for key in keys {
            guard let snapshot = try await store.snapshot(for: key) else {
                throw NativeSourcePreparationFailure.notAuthorized
            }
            snapshots.append(snapshot)
        }
        return snapshots
    }

    /// Revalidate the frozen recipe without reconstructing program geometry and routes. Those pure
    /// values are already bound to the exact processing inputs; access and source format are not.
    private func verifyProductionSources(recipe: MixerRecipe, model: ShowDocumentModel) async throws {
        guard let episode = model.episode(recipe.episode),
              EpisodeProcessingInputs(episode) == recipe.dependencies else {
            throw MixerFailure.staleDependencies
        }
        let sources = try await resolveSources(episode.sources)
        if episode.alignment?.acceptedMap != nil {
            try await pipeline.activate(model: model, episode: recipe.episode)
            _ = try await pipeline.verifiedAcceptedMap(model: model, episode: recipe.episode)
        }
        var seen: Set<SourceID> = []
        for route in recipe.routes where seen.insert(route.source.source).inserted {
            let snapshot = route.source
            let admission = try await waveformSource(snapshot.source, sources: sources)
            let format = try await AlignedAuditionWindowReader.inspectFormat(
                sourceURL: admission.url, source: snapshot.source,
                matching: admission.witness, decoder: pipeline.decoder)
            try await reverify(admission)
            guard snapshot == MixerSourceSnapshot(source: snapshot.source,
                witness: admission.witness, interpretation: format) else {
                throw MixerFailure.staleDependencies
            }
        }
        for snapshot in recipe.audioSources {
            let admission = try await supplementalAdmission(snapshot.source, episode: episode)
            let format = try await AlignedAuditionWindowReader.inspectFormat(
                sourceURL: admission.read.location, source: snapshot.source,
                matching: admission.read.witness, decoder: pipeline.decoder)
            try await admission.read.validateCurrentAccess()
            guard snapshot == MixerSourceSnapshot(source: snapshot.source,
                witness: admission.read.witness, interpretation: format,
                accessGeneration: admission.generation) else {
                throw MixerFailure.staleDependencies
            }
        }
        if episode.alignment?.acceptedMap != nil {
            _ = try await pipeline.verifiedAcceptedMap(model: model, episode: recipe.episode)
        }
        try Task.checkCancellation()
    }

    func renderProductionOffline(
        recipe: MixerRecipe, model: ShowDocumentModel,
        isCurrent: @escaping @Sendable () async throws -> Bool,
        sink: @escaping @Sendable (MixerPCMOutput) async throws -> Void
    ) async throws {
        try await verifyProductionSources(recipe: recipe, model: model)
        try await withProductionConsumer(recipe: recipe, model: model) { [self] consumer in
            // productionPCM checks admitted sources across each window; the caller checks the
            // frozen document here and fully revalidates sources before accepting the render.
            try await MixerOfflineRenderer.render(recipe: recipe, isCurrent: isCurrent,
                input: { [self] frames in
                    try await productionPCM(recipe: recipe, model: model, frames: frames, consumer: consumer)
                },
                sink: sink)
        }
        try await verifyProductionSources(recipe: recipe, model: model)
    }

    func dependentCounts(episode episodeID: EpisodeID) async -> DependentCounts {
        await coordinator.states().values.reduce(into: DependentCounts(total: 0, stale: 0)) { counts, state in
            guard state.key?.map?.episode == episodeID else { return }
            counts.total += 1
            if case .stale = state { counts.stale += 1 }
        }
    }

    struct CleanupPreparation: Sendable {
        let plan: PrimaryCleanupPlan
        let identities: [SourceID: String]
        var renderBytes: [SourceID: Int] = [:]
    }

    struct CleanupAudio: Sendable {
        let start: Double
        let duration: Double
        let channels: [SpeakerID: [Float]]
    }

    struct CleanupTranscriptionWindow: Sendable {
        let coreFrames: Range<Int64>
        let audioFrames: Range<Int64>
    }

    static func cleanupTranscriptionWindows(start: Double, end: Double) throws -> [CleanupTranscriptionWindow] {
        guard start.isFinite, end.isFinite, (-86_400...86_400).contains(start),
              (-86_400...86_400).contains(end), end > start else {
            throw CleanupFailure(reason: "The transcription range must contain finite supported aligned times.")
        }
        let first = Int64((start * 48_000).rounded()), last = Int64((end * 48_000).rounded())
        guard last > first else { throw CleanupFailure(reason: "The transcription range contains no audio frames.") }
        var windows: [CleanupTranscriptionWindow] = []
        var cursor = first
        while cursor < last {
            let coreEnd = min(last, cursor + 28 * 48_000)
            windows.append(CleanupTranscriptionWindow(coreFrames: cursor..<coreEnd,
                audioFrames: max(first, cursor - 48_000)..<min(last, coreEnd + 48_000)))
            cursor = coreEnd
        }
        return windows
    }

    private struct CleanupFailure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    func prepareCleanup(
        model: ShowDocumentModel, episode episodeID: EpisodeID, requireReady: Bool = true
    ) async throws -> CleanupPreparation {
        guard let episode = model.episode(episodeID) else { throw AlignmentAcceptanceError.episodeNotFound(episodeID) }
        let sources = try await resolveSources(episode.sources)
        try await pipeline.activate(model: model, episode: episodeID)
        let map = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        let plan = PrimaryCleanupPlan.make(model: model, episode: episodeID, map: map)
        var identities: [SourceID: String] = [:]
        var renderBytes: [SourceID: Int] = [:]
        guard plan.isReady || !requireReady else { return CleanupPreparation(plan: plan, identities: identities) }
        for lane in plan.lanes {
            let admission = try await waveformSource(lane.primary.sourceID, sources: sources)
            let format = try await pipeline.decoder.withDecodingCursor(admission.url, source: lane.primary.sourceID) {
                $0.interpretation
            }
            guard let channel = lane.primary.channel.value, channel < format.channelCount,
                  format.sourceSampleRate == lane.sourceRate, format.frames.validFrames == lane.sourceFrames else {
                throw CleanupFailure(reason: "\(lane.name): the Primary's channel or measured format no longer matches its accepted placement.")
            }
            try await reverify(admission)
            identities[lane.primary.sourceID] = try cleanupIdentity(admission)
            renderBytes[lane.primary.sourceID] = try AlignmentPipeline.adaptiveAudioReservationBytes(
                channels: format.channelCount, sourceRate: lane.sourceRate)
        }
        return CleanupPreparation(plan: plan, identities: identities, renderBytes: renderBytes)
    }

    private func cleanupIdentity(_ admission: WaveformSourceAdmission) throws -> String {
        let live = admission.witness
        let witness: RawSourceIdentity
        if let identity = admission.record.recordedIdentity, identity.confirmation == .userConfirmed,
           let recorded = identity.rawWitness,
           recorded.version == live.version, recorded.volumeUUID == live.volumeUUID,
           recorded.inode == live.inode, recorded.sizeBytes == live.sizeBytes,
           recorded.mode == live.mode, recorded.dataless == live.dataless,
           recorded.birthSeconds == live.birthSeconds, recorded.birthNanoseconds == live.birthNanoseconds,
           recorded.modificationSeconds == live.modificationSeconds,
           recorded.modificationNanoseconds == live.modificationNanoseconds {
            // Device numbers and filesystem IDs belong to a mount. Keep the saved artifact identity
            // for the same file; admission and reverify still compare complete live witnesses.
            witness = recorded
        } else {
            witness = live
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return SHA256.hash(data: try encoder.encode(witness)).map { String(format: "%02x", $0) }.joined()
    }

    private func cleanupSamples(
        model: ShowDocumentModel, episode: EpisodeID, lane: CleanupSpeakerLane,
        admission: WaveformSourceAdmission, map: AlignedTimelineMap, start: Double, end: Double
    ) async throws -> [Float] {
        guard let channel = lane.primary.channel.value,
              lane.sourceRange(start: start, end: end) != nil
        else { throw CleanupFailure(reason: "\(lane.name): the requested audio crosses unsupported timing.") }
        let firstFrame = Int64((start * 48_000).rounded())
        let endFrame = Int64((end * 48_000).rounded())
        guard endFrame > firstFrame, endFrame - firstFrame <= 30 * 48_000 else {
            throw CleanupFailure(reason: "\(lane.name): the transcription audio window must contain at most 30 seconds.")
        }
        var samples: [Float] = []
        samples.reserveCapacity(Int(endFrame - firstFrame))
        var frame = firstFrame
        while frame < endFrame {
            try Task.checkCancellation()
            let count = min(Int64(5 * 48_000), endFrame - frame)
            let frames = frame..<(frame + count)
            let audio: [Float]
            if model.episode(episode)?.alignment?.acceptedMap?.sourceCorrections?
                .contains(where: { $0.source == lane.primary.sourceID }) == true {
                let channels = try await pipeline.adaptiveAudioWindow(
                    model: model, episode: episode, source: lane.primary.sourceID,
                    sourceURL: admission.url, matching: admission.witness,
                    outputFrames: frames)
                guard channels.indices.contains(channel) else { throw WaveformWindowError.invalidSamples }
                audio = channels[channel]
            } else {
                guard let group = map.groups.first(where: {
                    $0.placements.contains { $0.occurrence.source == lane.primary.sourceID }
                }) else { throw WaveformWindowError.mapDoesNotMatchSource }
                audio = try await AlignedAuditionWindowReader.readWindow(
                    sourceURL: admission.url, source: lane.primary.sourceID, matching: admission.witness,
                    decoder: pipeline.decoder, groupMap: group, decodedChannel: channel,
                    outputFrames: frames)
            }
            guard audio.count == count else { throw WaveformWindowError.invalidSamples }
            samples.append(contentsOf: audio)
            frame += count
        }
        try await reverify(admission)
        return samples
    }

    func cleanupPreview(
        model: ShowDocumentModel, episode episodeID: EpisodeID, start: Double, duration: Double,
        respectWorkingRange: Bool = true, applyingCuts: Bool = true, revealingCut: UUID? = nil
    ) async throws -> CleanupAudio {
        let prepared = try await prepareCleanup(model: model, episode: episodeID, requireReady: respectWorkingRange)
        guard (!respectWorkingRange || prepared.plan.isReady), !prepared.plan.lanes.isEmpty,
              let episode = model.episode(episodeID) else {
            throw CleanupFailure(reason: prepared.plan.blockers.joined(separator: "\n"))
        }
        guard start.isFinite, duration.isFinite, duration > 0,
              abs(start) <= 86_400, abs(start + duration) <= 86_400 else {
            throw CleanupFailure(reason: "Choose a finite aligned window of at most 30 seconds within the supported timeline.")
        }
        let first = (start * 48_000).rounded(), last = ((start + duration) * 48_000).rounded()
        let start = first / 48_000, end = last / 48_000, duration = (last - first) / 48_000
        guard last > first, last - first <= 30 * 48_000 else {
            throw CleanupFailure(reason: "The preview window must contain between one frame and 30 seconds.")
        }
        let cuts = try episode.manualCutTimeline(revealing: revealingCut)
        if applyingCuts, !cuts.removals.isEmpty {
            var channels: [SpeakerID: [Float]] = [:]
            for frames in cuts.alignedRanges(forEditedFrames: Int64(first)..<Int64(last)) {
                let piece = try await cleanupPreview(model: model, episode: episodeID,
                    start: Double(frames.lowerBound) / 48_000, duration: Double(frames.count) / 48_000,
                    respectWorkingRange: respectWorkingRange, applyingCuts: false)
                for (speaker, samples) in piece.channels { channels[speaker, default: []] += samples }
            }
            guard channels.count == prepared.plan.lanes.count,
                  channels.values.allSatisfy({ $0.count == Int(last - first) }) else {
                throw WaveformWindowError.invalidSamples
            }
            return CleanupAudio(start: start, duration: duration, channels: channels)
        }
        let sources = try await resolveSources(episode.sources)
        let map = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        let count = Int(last - first)
        var channels: [SpeakerID: [Float]] = [:]
        for lane in prepared.plan.lanes {
            var output = [Float](repeating: 0, count: count)
            let admission = try await waveformSource(lane.primary.sourceID, sources: sources)
            for region in lane.regions {
                let lo = max(start, region.alignedStart, respectWorkingRange ? lane.start : -.infinity)
                let hi = min(end, region.alignedEnd, respectWorkingRange ? lane.end : .infinity)
                guard hi > lo, (hi * 48_000).rounded() > (lo * 48_000).rounded() else { continue }
                let samples = try await cleanupSamples(model: model, episode: episodeID, lane: lane,
                    admission: admission, map: map, start: lo, end: hi)
                let offset = max(0, Int((lo * 48_000).rounded() - first))
                let copied = min(samples.count, count - offset)
                guard copied >= 0 else { throw WaveformWindowError.invalidSamples }
                output.replaceSubrange(offset..<(offset + copied), with: samples.prefix(copied))
            }
            Self.applySpeakerMutes(episode.activeSpeakerMuteRegions.filter { $0.speaker == lane.speaker },
                to: &output, frames: Int64(first)..<Int64(last))
            channels[lane.speaker] = output
        }
        _ = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        return CleanupAudio(start: start, duration: duration, channels: channels)
    }

    private static func applySpeakerMutes(_ regions: [SpeakerMuteRegion], to samples: inout [Float],
                                          frames: Range<Int64>) {
        for region in regions {
            let lo = max(frames.lowerBound, region.startFrame), hi = min(frames.upperBound, region.endFrame)
            if hi > lo {
                let offset = Int(lo - frames.lowerBound)
                samples.replaceSubrange(offset..<(offset + Int(hi - lo)), with: repeatElement(0, count: Int(hi - lo)))
            }
        }
    }

    private actor CleanupLaneQueue {
        let count: Int
        private var cursor = 0
        init(count: Int) { self.count = count }
        func next() -> Int? {
            guard cursor < count else { return nil }
            defer { cursor += 1 }
            return cursor
        }
    }

    typealias CleanupWindowTranscriber = @Sendable ([Float]) async throws -> PCMTranscript

    func transcribeCleanup(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        modelURL: URL, weights: LocalWhisperWeights, configuration: TranscriptionConfiguration,
        concurrency: TranscriptionConcurrency = .one,
        workerPool: TranscriptionWorkerPool? = nil,
        progress: @escaping @Sendable (CleanupTranscriptionProgress) async -> Void
    ) async throws -> [SpeakerTranscript] {
        try await transcribeCleanupWorkers(model: model, episode: episodeID,
            modelRevision: configuration.revision(weights: weights) + "/" + TranscriptionChunking.pausePreferred.revision,
            concurrency: concurrency, workerPool: workerPool,
            resources: { try TranscriptionResources(weights: weights, configuration: configuration, renderBytes: $0) },
            makeTranscriber: {
                let engine = try await LocalWhisper.load(url: modelURL, weights: weights, configuration: configuration)
                return { try await engine.transcribeWindow(pcm: $0, sampleRate: 48_000) }
            },
            progress: progress)
    }

    func transcribeCleanup(
        model: ShowDocumentModel, episode episodeID: EpisodeID, modelRevision: String,
        concurrency: TranscriptionConcurrency = .one,
        workerPool: TranscriptionWorkerPool? = nil,
        chunking: TranscriptionChunking = .pausePreferred,
        transcribeWindow: @escaping @Sendable ([Float]) async throws -> PCMTranscript,
        progress: @escaping @Sendable (CleanupTranscriptionProgress) async -> Void
    ) async throws -> [SpeakerTranscript] {
        try await transcribeCleanupWorkers(model: model, episode: episodeID, modelRevision: modelRevision,
            concurrency: concurrency, workerPool: workerPool,
            chunking: chunking,
            resources: { _ in .init() }, makeTranscriber: { transcribeWindow }, progress: progress)
    }

    func transcribeCleanupWorkers(
        model: ShowDocumentModel, episode episodeID: EpisodeID, modelRevision: String,
        concurrency: TranscriptionConcurrency,
        workerPool: TranscriptionWorkerPool?,
        chunking: TranscriptionChunking = .pausePreferred,
        resources: @escaping @Sendable (Int) throws -> TranscriptionResources,
        makeTranscriber: @escaping @Sendable () async throws -> CleanupWindowTranscriber,
        progress: @escaping @Sendable (CleanupTranscriptionProgress) async -> Void
    ) async throws -> [SpeakerTranscript] {
        let preparation = try await prepareCleanup(model: model, episode: episodeID)
        guard preparation.plan.isReady, let revision = preparation.plan.alignmentRevision,
              let episode = model.episode(episodeID) else {
            throw CleanupFailure(reason: preparation.plan.blockers.joined(separator: "\n"))
        }
        let sources = try await resolveSources(episode.sources)
        let map = try await pipeline.verifiedAcceptedMap(model: model, episode: episodeID)
        let total = preparation.plan.lanes.reduce(0.0) { $0 + $1.end - $1.start }
        let requests = try preparation.plan.lanes.map { lane in
            guard let bytes = preparation.renderBytes[lane.primary.sourceID] else {
                throw CleanupFailure(reason: "The Primary's render resource requirements could not be verified.")
            }
            return try resources(bytes)
        }
        let workerPool = workerPool ?? TranscriptionWorkerPool(concurrency: concurrency)
        let reporter = CleanupTranscriptionReporter(workerLimit: concurrency.rawValue, sink: progress)
        await reporter.report(CleanupTranscriptionProgress(stage: .waiting, speaker: "",
            speakerIndex: 0, speakerCount: preparation.plan.lanes.count,
            windowIndex: 0, windowCount: 0, alignedStart: 0, alignedEnd: 0,
            completedSeconds: 0, totalSeconds: total))
        let queue = CleanupLaneQueue(count: preparation.plan.lanes.count)
        let ordered = try await withThrowingTaskGroup(of: [(Int, SpeakerTranscript)].self) { group in
            for _ in 0..<min(concurrency.rawValue, preparation.plan.lanes.count) {
                group.addTask {
                    var results: [(Int, SpeakerTranscript)] = []
                    while let index = await queue.next() {
                        try Task.checkCancellation()
                        let transcript = try await workerPool.withAdmission(resources: requests[index]) {
                            let lane = preparation.plan.lanes[index]
                            await reporter.report(CleanupTranscriptionProgress(stage: .loading, speaker: lane.name,
                                speakerIndex: index + 1, speakerCount: preparation.plan.lanes.count,
                                windowIndex: 0, windowCount: 0, alignedStart: lane.start, alignedEnd: lane.end,
                                completedSeconds: 0, totalSeconds: total))
                            let transcribeWindow = try await makeTranscriber()
                            try Task.checkCancellation()
                            return try await self.transcribeCleanupLane(model: model, episodeID: episodeID,
                                lane: preparation.plan.lanes[index], laneIndex: index,
                                speakerCount: preparation.plan.lanes.count, sources: sources, map: map,
                                expectedIdentity: preparation.identities[preparation.plan.lanes[index].primary.sourceID],
                                revision: revision, modelRevision: modelRevision,
                                workingRange: episode.cleanup?.explicitWorkingRange, total: total,
                                chunking: chunking,
                                transcribeWindow: transcribeWindow, reporter: reporter)
                        }
                        results.append((index, transcript))
                    }
                    return results
                }
            }
            var results: [(Int, SpeakerTranscript)] = []
            for try await batch in group { results.append(contentsOf: batch) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
        try Task.checkCancellation()
        await reporter.report(CleanupTranscriptionProgress(stage: .verifying, speaker: "",
            speakerIndex: preparation.plan.lanes.count, speakerCount: preparation.plan.lanes.count,
            windowIndex: 0, windowCount: 0, alignedStart: 0, alignedEnd: 0,
            completedSeconds: total, totalSeconds: total))
        let final = try await prepareCleanup(model: model, episode: episodeID)
        guard final.plan.isReady, final.identities == preparation.identities else { throw DecodeFailure.sourceIdentityMismatch }
        return ordered
    }

    private func transcribeCleanupLane(
        model: ShowDocumentModel, episodeID: EpisodeID, lane: CleanupSpeakerLane, laneIndex: Int,
        speakerCount: Int, sources: [AlignmentSource], map: AlignedTimelineMap,
        expectedIdentity: String?, revision: Int, modelRevision: String,
        workingRange: EpisodeWorkingRange?, total: Double,
        chunking: TranscriptionChunking,
        transcribeWindow: @escaping @Sendable ([Float]) async throws -> PCMTranscript,
        reporter: CleanupTranscriptionReporter
    ) async throws -> SpeakerTranscript {
        var completed = 0.0
        let admission = try await waveformSource(lane.primary.sourceID, sources: sources)
        let identity = try cleanupIdentity(admission)
        guard identity == expectedIdentity else { throw DecodeFailure.sourceIdentityMismatch }
        var words: [TranscriptWord] = []
        var planner = try TranscriptionChunkPlanner(start: lane.start, end: lane.end, policy: chunking)
        var windowIndex = 0
        while let candidate = planner.candidate {
            try Task.checkCancellation()
            windowIndex += 1
            func update(_ stage: CleanupTranscriptionProgress.Stage, window: TranscriptionWindow) -> CleanupTranscriptionProgress {
                CleanupTranscriptionProgress(stage: stage, speaker: lane.name,
                    speakerIndex: laneIndex + 1, speakerCount: speakerCount,
                    windowIndex: windowIndex, windowCount: planner.candidate == nil ? windowIndex : 0,
                    alignedStart: Double(window.coreFrames.lowerBound) / 48_000,
                    alignedEnd: Double(window.coreFrames.upperBound) / 48_000,
                    completedSeconds: completed, totalSeconds: total)
            }
            await reporter.report(update(.rendering, window: candidate))
            let audioStart = Double(candidate.audioFrames.lowerBound) / 48_000
            let audioEnd = Double(candidate.audioFrames.upperBound) / 48_000
            var pcm: [Float]
            do {
                pcm = try await cleanupSamples(model: model, episode: episodeID, lane: lane,
                    admission: admission, map: map, start: audioStart, end: audioEnd)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                let detail = (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
                throw CleanupFailure(reason: "Could not prepare \(lane.name)'s Primary, \(lane.sourceName), at aligned \(String(format: "%.3f", audioStart))–\(String(format: "%.3f", audioEnd)) seconds. \(detail)")
            }
            let window = try planner.next(pcm: pcm)
            // Keep the selected window's right context; re-render overlap on the next iteration.
            pcm.removeLast(pcm.count - window.audioFrames.count)
            let start = Double(window.audioFrames.lowerBound) / 48_000
            await reporter.report(update(.recognizing, window: window))
            let transcript = try await transcribeWindow(pcm)
            try Task.checkCancellation()
            for segment in transcript.segments {
                if segment.text == "[BLANK_AUDIO]" { continue }
                if let a = segment.startSeconds, let b = segment.endSeconds {
                    guard window.owns(startSeconds: a, endSeconds: b) else { continue }
                    let lo = start + a, hi = start + b
                    if let range = lane.sourceRange(start: lo, end: hi) {
                        words.append(TranscriptWord(text: segment.text, sourceStartFrame: range.lowerBound,
                            sourceEndFrame: range.upperBound, alignedStart: lo, alignedEnd: hi))
                        continue
                    }
                }
                // Preserve recognized but untimed text; never spread it across neighboring words.
                words.append(TranscriptWord(text: segment.text))
            }
            completed = Double(window.coreFrames.upperBound - Int64((lane.start * 48_000).rounded())) / 48_000
            await reporter.report(update(.completedWindow, window: window))
        }
        try await reverify(admission)
        return SpeakerTranscript(speaker: lane.speaker, primary: lane.primary, sourceRate: lane.sourceRate,
            sourceIdentity: identity, alignmentRevision: revision, model: modelRevision,
            workingRange: workingRange, words: words)
    }

    func shutdown() async {
        playbackDialogue = PlaybackDialogueCache()
        await coordinator.shutdown()
    }

    func openedEpisodes(for documentID: ObjectIdentifier) -> [EpisodeID] {
        openedDocuments.episodes(for: documentID)
    }

    private func publicationReconciler(for episodeID: EpisodeID) -> VerifiedDocumentReconciler {
        if let reconciler = publicationReconcilers[episodeID] { return reconciler }
        let reconciler = VerifiedDocumentReconciler()
        publicationReconcilers[episodeID] = reconciler
        return reconciler
    }

    /// Recording-only admission. Assets share the access ledger but never receive recording work grants.
    /// Bookmark and File Provider metadata I/O must not occupy the actor that produces raw PCM.
    @concurrent
    nonisolated private func resolveSources(_ records: [SourceRecord],
                                             session: PlaybackVerification? = nil) async throws -> [AlignmentSource] {
        var values: [AlignmentSource] = []
        let evaluator = SourceAvailabilityEvaluator(context: access)
        let recordings = records.filter(\.isRecording)
        var snapshots: [DeviceAccessKey: DeviceAccessSnapshot] = [:]
        if session != nil {
            guard let store = accessStore as? any DeviceAccessSnapshotStore else { throw MixerFailure.staleDependencies }
            let keys = Set(recordings.map { DeviceAccessKey(showID: showID, sourceID: $0.id) })
            snapshots = try await store.snapshots(for: keys)
        }
        for source in recordings {
            try Task.checkCancellation()
            let key = DeviceAccessKey(showID: showID, sourceID: source.id)
            let record = session == nil ? try await sourceAccess.record(for: key) : snapshots[key]?.record
            let evaluation = evaluator.evaluate(key: key, record: record, setting: .on)
            if let refreshed = evaluation.refreshedRecord {
                if session != nil {
                    guard let store = accessStore as? any DeviceAccessConditionalStore, let old = snapshots[key],
                          let updated = try await store.replace(refreshed, matching: old)
                    else { throw MixerFailure.staleDependencies }
                    snapshots[key] = updated
                } else {
                    try await sourceAccess.refresh(refreshed)
                }
            }
            guard let url = evaluation.resolvedURL,
                  evaluation.observation.access == .granted,
                  evaluation.observation.identity == .matchesRecorded,
                  evaluation.observation.location == .present,
                  evaluation.observation.residency == .local
            else {
                values.append(AlignmentSource(id: source.id, url: URL(fileURLWithPath: "/"), availability: .off))
                await coordinator.removeSource(source.id)
                continue
            }
            let revision = access.withScopedAccess(to: url) { scoped -> SourceRevision? in
                guard case let .success(metadata) = access.io.metadata(at: scoped),
                      metadata.isReadable.value == true,
                      let recorded = record?.recordedIdentity?.fingerprint
                else { return nil }
                return .verifiedMetadata(source.id, recorded: recorded, observed: metadata.fingerprint)
            }
            if let revision {
                await coordinator.updateSource(revision)
                values.append(AlignmentSource(
                    id: source.id, url: url, availability: .on,
                    recordedFingerprint: record?.recordedIdentity?.fingerprint
                ))
            } else {
                await coordinator.removeSource(source.id)
                values.append(AlignmentSource(id: source.id, url: url, availability: .off))
            }
        }
        session?.setRecordings(values, snapshots: snapshots)
        return values
    }

    /// Resolves only the app's device-local access records. It never opens a source, reads source metadata or
    /// registers a revision; explicit Analyze/Audition actions perform those content-gateway preparations.
    private func resolveLocations(_ records: [SourceRecord]) async throws -> [AlignmentSource] {
        var values: [AlignmentSource] = []
        for source in records.filter(\.isRecording) {
            let key = DeviceAccessKey(showID: showID, sourceID: source.id)
            let record = try await sourceAccess.record(for: key)
            guard let bookmark = record?.bookmark else {
                values.append(AlignmentSource(id: source.id, url: URL(fileURLWithPath: "/"), availability: .off))
                continue
            }
            if case let .resolved(url, _) = access.io.resolveBookmark(bookmark) {
                values.append(AlignmentSource(id: source.id, url: url, availability: .on))
            } else {
                values.append(AlignmentSource(id: source.id, url: URL(fileURLWithPath: "/"), availability: .off))
            }
        }
        return values
    }

    #if DEBUG
    private func seedFixtureDependentIfRequested(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID
    ) async {
        guard UserDefaults.standard.bool(forKey: "WWUITestAlignmentFixture"),
              !seededFixtureDependents.contains(episodeID),
              let revision = model.episode(episodeID)?.alignment?.acceptedRevision
        else { return }
        seededFixtureDependents.insert(episodeID)
        let asset = AssetSpec(kind: "ww.uitest.alignment-dependent", revision: 1)
        let map = MapRevisionReference(episode: episodeID, revision: revision)
        await coordinator.setAssetRevision(asset)
        await coordinator.acceptMap(map)
        let job = await coordinator.submit(
            DerivedSlot("ww.uitest.alignment-dependent.\(episodeID)"),
            key: DerivedAssetKey(asset: asset, map: map)
        ) {
            Data("synthetic-dependent".utf8)
        }
        _ = await job.outcome
    }
    #endif
}

@MainActor
enum AlignmentRuntimeProvider {
    private static var runtimes: [ShowID: AlignmentRuntime] = [:]
    private static var creations: [ShowID: Task<AlignmentRuntime, Error>] = [:]

    static func runtime(
        for document: ShowDocument,
        episode episodeID: EpisodeID
    ) async throws -> AlignmentRuntime {
        try await document.ensureVerifiedEpisodeLoaded(episodeID)
        let showID = document.store.residentModel.show.id
        let runtime: AlignmentRuntime
        if let existing = runtimes[showID] {
            runtime = existing
        } else if let creation = creations[showID] {
            runtime = try await creation.value
        } else {
            let creation = Task { @MainActor in
                try await AlignmentRuntime.make(
                    showID: showID,
                    accessStore: SetupEngineProvider.store,
                    access: SetupEngineProvider.context
                )
            }
            creations[showID] = creation
            do {
                runtime = try await creation.value
                runtimes[showID] = runtime
                creations[showID] = nil
            } catch {
                creations[showID] = nil
                throw error
            }
        }
        if let verified = document.verifiedModel, let publication = document.publication {
            await runtime.activateOpened(
                verified,
                episode: episodeID,
                documentID: ObjectIdentifier(document),
                publication: publication
            )
        }
        return runtime
    }

    /// Only the app may bind an untrusted package inventory to its actual open ShowDocument. This
    /// private snapshot is not an edit authorization or a protection/fade/publication proof.
    static func sourceInventorySnapshot(
        for document: ShowDocument, episode episodeID: EpisodeID
    ) async throws -> OpenEpisodeSourceSnapshot {
        try await OpenEpisodeSourceSnapshot.issue(for: document, episode: episodeID)
    }

    static func reconcileActive(for document: ShowDocument) {
        guard let runtime = runtimes[document.store.residentModel.show.id],
              let publication = document.publication else { return }
        let documentID = ObjectIdentifier(document)
        Task {
            for episode in await runtime.openedEpisodes(for: documentID) {
                do {
                    try await document.ensureVerifiedEpisodeLoaded(episode)
                    guard document.publication == publication, let model = document.verifiedModel else { return }
                    await runtime.activateOpened(
                        model, episode: episode, documentID: documentID, publication: publication
                    )
                } catch is CancellationError {
                    return
                } catch {
                    document.presentError(error)
                    return
                }
            }
        }
    }
}
