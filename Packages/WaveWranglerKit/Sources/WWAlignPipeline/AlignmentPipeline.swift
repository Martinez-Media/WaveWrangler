import Foundation
import WWCore
import WWDecode
import WWDerived
import WWPersistence
import WWTimeMap

/// Everything one analysis run produced: the metadata-only plan, the facts of every probed source, each
/// epoch's proposal or abstention (with full evidence) and every failure, typed.
public struct AlignmentAnalysisReport: Sendable {
    public let plan: AlignmentPlan
    /// Facts of every source probed in this run.
    public let facts: [SourceID: SourceFacts]
    public let probes: [SourceID: PipelineJobResult]
    public let analyses: [RecordingEpochID: PipelineJobResult]
    /// Decoded analysis payloads (proposal or abstention) of the analyses that are available.
    public let records: [RecordingEpochID: EpochAnalysisRecord]
    public let sourceFailures: [SourceID: AlignmentWorkFailure]
    public let epochFailures: [RecordingEpochID: AlignmentWorkFailure]
    /// The accepted revision used to project a speaker pair into the shared timeline. A later
    /// revision (including Undo) invalidates the proposal, even if its audio-derived key is current.
    public let referenceRevision: Int?
    public let references: [RecordingEpochID: AlignmentReferenceChoice]
    public let speakerAssignments: [SpeakerAssignment]?
    public var adaptiveRecords: [RecordingEpochID: AdaptiveAnalysisRecord] = [:]
}

/// Metadata-only state for the Alignment workspace. Producing this value never probes, opens, hashes,
/// decodes or analyzes a source; it only combines the episode structure, registered source revisions and
/// the accepted map. `states` therefore reports current accepted decisions or an honest pending/unsupported
/// state until the person explicitly requests analysis.
public struct AlignmentInspectionSnapshot: Sendable {
    public let plan: AlignmentPlan
    public let states: [EpochAlignmentState]
    public let acceptedMap: AlignedTimelineMap?
    public let acceptedRevision: Int?
    public let speakerMatches: [RecordingEpochID: [SpeakerMatchOption]]

    public func speakerMatches(
        in episode: Episode, channelCounts: [SourceID: Int]
    ) -> [RecordingEpochID: [SpeakerMatchOption]] {
        guard episode.id == plan.episode else { return [:] }
        var counts = Dictionary(uniqueKeysWithValues: episode.alignmentSources.compactMap { source in
            source.observations.channelCount.value.map { (source.id, $0) }
        })
        counts.merge(channelCounts) { _, measured in measured }
        return Dictionary(uniqueKeysWithValues: plan.epochs.map {
            ($0.epoch, AlignmentPlanner.speakerMatches(
                episode: episode, plan: plan, accepted: acceptedMap,
                targetEpoch: $0.epoch, channelCounts: counts
            ))
        })
    }
}

/// Why aligned assets were not rendered at all. Nothing was opened.
public enum AlignedAssetRefusal: Error, Sendable, Equatable {
    case episodeNotFound(EpisodeID)
    case noAcceptedMap
    /// The document's accepted revision is not the one the coordinator publishes for (activate it first).
    case acceptedMapNotActive(document: Int, coordinator: Int?)
    case mapNotApplicable([MapStaleness])
    case mapUnreadable(MapHistoryError)
    /// The accepted map no longer matches the sources, format or placements it was accepted against.
    case mapStale([AlignmentDependencyChange])
    /// The coordinator is not publishing for this exact map content (a different map with the same revision
    /// number is active, or this one was never activated).
    case acceptedMapContentNotActive
    /// The output-settings policy refused the renderable sources' interpretations.
    case outputSettings(OutputSettingsFailure)
    /// The policy's rate is not a valid nominal rate (unreachable for grid rates; explicit, never a guess).
    case outputRateInvalid(Int)
    case coordinatorShutDown
}

/// What one aligned-asset run did, per recorder group.
public struct AlignedAssetReport: Sendable, Equatable {
    public let revision: MapRevisionReference
    /// The `OutputSettingsPolicy` decision over every renderable source of the episode (nil when no
    /// source was renderable). Every group is rendered at its one rate.
    public let outputSettings: OutputSettingsDecision?
    public let groups: [GroupRenderReport]
    /// Placed sources whose channels were not rendered, and why.
    public let notRendered: [SourceID: NotRenderedReason]

    public var outputRate: Int? { outputSettings?.settings.sampleRate }

    /// Every group rendered (or reused) every segment.
    public var isComplete: Bool { groups.allSatisfy { $0.failure == nil } }
}

/// The headless alignment pipeline (WW-021 / WW-023). It never runs on the main actor; all content access
/// goes through `SourceDecoder` cursors, only for eligible sources; every result publishes through the
/// coordinator. See `AlignmentPipelineConfiguration` for the module's hard rules.
public final class AlignmentPipeline: Sendable {
    public let coordinator: DerivedJobCoordinator
    public let decoder: SourceDecoder
    public let configuration: AlignmentPipelineConfiguration
    let gate: ResourceGate
    let adaptivePCMCache = AdaptiveAudioPCMCache()
    let adaptivePCMPreparations = SharedAudioWork<AdaptiveAudioPCMCache.Key, AdaptivePCM>()
    let mapContexts = AcceptedMapContextCache()
    let ledger = AcceptanceLedger()
    let activation = AsyncSerial()
    /// Group renders (they hold gateway cursors outside coordinator jobs); `shutdown()` awaits them.
    let renders = TrackedWork()
    #if DEBUG
    let hooks: AlignmentPipelineTestHooks
    #endif

    public init(coordinator: DerivedJobCoordinator, decoder: SourceDecoder, configuration: AlignmentPipelineConfiguration = AlignmentPipelineConfiguration()) {
        self.coordinator = coordinator
        self.decoder = decoder
        self.configuration = configuration
        gate = ResourceGate(permits: configuration.concurrency, budgetBytes: configuration.analysisMemoryBudgetBytes)
        #if DEBUG
        hooks = AlignmentPipelineTestHooks()
        #endif
    }

    #if DEBUG
    /// Synthetic UI-fixture seam: records the same dependency recipe production acceptance would persist,
    /// without decoding or inventing source facts.
    public static func fixtureDependencyRecipe(
        map: AlignedTimelineMap,
        revisions: [SourceRevision],
        format: FormatRevision = .current
    ) -> RecipeReference? {
        let tokens = Dictionary(uniqueKeysWithValues: revisions.map { ($0.source, $0.token) })
        return MapDependencies.digest(map: map, tokens: tokens, format: format)
            .map { MapDependencies.recipe(digest: $0, format: format) }
    }
    #endif

    #if DEBUG
    init(coordinator: DerivedJobCoordinator, decoder: SourceDecoder, configuration: AlignmentPipelineConfiguration = AlignmentPipelineConfiguration(), testHooks: AlignmentPipelineTestHooks) {
        self.coordinator = coordinator
        self.decoder = decoder
        self.configuration = configuration
        gate = ResourceGate(permits: configuration.concurrency, budgetBytes: configuration.analysisMemoryBudgetBytes)
        hooks = testHooks
    }
    #endif

    var environment: PipelineEnvironment {
        #if DEBUG
        PipelineEnvironment(coordinator: coordinator, decoder: decoder, configuration: configuration, gate: gate, hooks: hooks)
        #else
        PipelineEnvironment(coordinator: coordinator, decoder: decoder, configuration: configuration, gate: gate)
        #endif
    }

    /// Stops the pipeline: refuses new renders, cancels every running one and the coordinator's jobs, and
    /// returns only once every render has finished, i.e. every gateway cursor it opened is closed. Call it
    /// before releasing source access. Idempotent.
    public func shutdown() async {
        let running = await renders.close()
        for entry in running { entry.cancel() }
        await coordinator.shutdown()
        for entry in running { await entry.wait() }
        await adaptivePCMCache.removeAll()
        await mapContexts.clear()
    }

    // MARK: Plan (metadata only)

    /// Decides which epochs are analyzed against which reference. Reads no content.
    ///
    /// - Parameters:
    ///   - sources: where each source is and its Setup availability.
    ///   - authorizations: the sources the person explicitly asked to align.
    ///   - preferredReference: the person's reference choice; otherwise the accepted map's reference, then
    ///     the first eligible source in episode order.
    ///   - preferredRecorderGroup: a replacement alignment's explicit recorder choice. If unavailable,
    ///     no other recorder silently replaces it. Ordinary inspection keeps the accepted reference.
    public func plan(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        sources: [AlignmentSource],
        authorizations: [ContentWorkAuthorization],
        preferredReference: SourceID? = nil,
        preferredRecorderGroup: RecorderGroupID? = nil
    ) async -> AlignmentPlan? {
        guard let episode = model.episode(episodeID) else { return nil }
        let registered = await coordinator.inputs.sources
        let eligibility = ContentEligibility(sources: sources, authorizations: authorizations, registered: registered)
        return AlignmentPlanner.plan(
            episode: episode, eligibility: eligibility, preferredReference: preferredReference,
            priorReference: Self.acceptedMap(model: model, episode: episodeID).flatMap { Self.referenceSource(of: $0.map) },
            preferredRecorderGroup: preferredRecorderGroup
        )
    }

    /// Builds the Alignment workspace's initial state without content access. Sources whose availability is
    /// ON are treated as eligible for planning only; no `ContentWorkAuthorization` is created and no decoder
    /// or derived job is called.
    public func inspect(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        sources: [AlignmentSource],
        preferredReference: SourceID? = nil
    ) async -> AlignmentInspectionSnapshot? {
        guard let episode = model.episode(episodeID) else { return nil }
        let registered = await coordinator.inputs.sources
        let eligibility = ContentEligibility(metadataPlanning: sources, registered: registered)
        let accepted = Self.acceptedMap(model: model, episode: episodeID).flatMap { value -> (map: AlignedTimelineMap, revision: Int)? in
            guard let applicability = try? episode.applicability(ofMapRevision: value.revision), applicability.isCurrent else { return nil }
            return value
        }
        let plan = AlignmentPlanner.plan(
            episode: episode, eligibility: eligibility, preferredReference: preferredReference,
            priorReference: accepted.flatMap { Self.referenceSource(of: $0.map) }
        )
        let states = AlignmentStateResolver.resolve(
            plan: plan, acceptedMap: accepted, analyses: [:], epochFailures: [:], sourceFailures: [:]
        )
        return AlignmentInspectionSnapshot(
            plan: plan, states: states, acceptedMap: accepted?.map, acceptedRevision: accepted?.revision,
            speakerMatches: Dictionary(uniqueKeysWithValues: plan.epochs.map {
                ($0.epoch, AlignmentPlanner.speakerMatches(
                    episode: episode, plan: plan, accepted: accepted?.map, targetEpoch: $0.epoch
                ))
            })
        )
    }

    // MARK: Analysis (consent-gated decode → estimator → proposals/abstentions)

    /// Prepares a manual map using header facts only. No samples are decoded and no estimator runs.
    public func prepareManual(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        sources: [AlignmentSource],
        authorizations: [ContentWorkAuthorization],
        preferredRecorderGroup: RecorderGroupID? = nil
    ) async throws -> AlignmentAnalysisReport {
        guard let plan = await plan(
            model: model, episode: episodeID, sources: sources, authorizations: authorizations,
            preferredRecorderGroup: preferredRecorderGroup
        ) else { throw AlignmentAcceptanceError.episodeNotFound(episodeID) }
        guard plan.reference != nil else { throw AlignmentAcceptanceError.noReference }
        await coordinator.setAssetRevision(AlignmentAssetKinds.sourceFacts)
        let registered = await coordinator.inputs.sources
        let eligibility = ContentEligibility(sources: sources, authorizations: authorizations, registered: registered)
        let admitted = plan.eligiblePlacedSources.compactMap { id in
            eligibility.admitted(id).map { (id, $0.source, $0.token) }
        }
        let coordinator = coordinator
        let environment = environment
        let results = await boundedMap(admitted, limit: configuration.concurrency) { entry in
            let (id, source, token) = entry
            return await coordinator.run(PipelineSlots.sourceFacts(id), key: SourceProbe.key(source: id, token: token)) { () throws(AlignmentWorkFailure) -> Data in
                let facts = try await SourceProbe.run(source, token: token, environment: environment)
                do { return try SourceFacts.encode(facts) }
                catch { throw .encoding(String(describing: error)) }
            }
        }
        try Task.checkCancellation()
        var facts: [SourceID: SourceFacts] = [:]
        var probes: [SourceID: PipelineJobResult] = [:]
        var failures: [SourceID: AlignmentWorkFailure] = [:]
        for (entry, result) in zip(admitted, results) {
            probes[entry.0] = result
            if let failure = result.typedFailure {
                failures[entry.0] = failure
            } else if let payload = coordinator.store.payload(for: result.key) {
                do { facts[entry.0] = try SourceFacts.decode(payload) }
                catch { failures[entry.0] = .encoding(String(describing: error)) }
            } else {
                failures[entry.0] = .encoding("the source facts are missing")
            }
        }
        guard let reference = plan.reference else { throw AlignmentAcceptanceError.noReference }
        guard facts[reference.source] != nil else {
            throw AlignmentAcceptanceError.referenceFactsUnavailable(reference.source)
        }
        return AlignmentAnalysisReport(
            plan: plan, facts: facts, probes: probes, analyses: [:], records: [:],
            sourceFailures: failures, epochFailures: [:],
            referenceRevision: model.episode(episodeID)?.alignment?.acceptedRevision, references: [:],
            speakerAssignments: nil
        )
    }

    /// Probes every eligible placed source (header only), then analyzes each planned epoch against the
    /// reference. Results are derived assets keyed by every M2-C5 component; nothing becomes a map until a
    /// person accepts it. Returns `nil` when the episode does not exist.
    public func analyze(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        sources: [AlignmentSource],
        authorizations: [ContentWorkAuthorization],
        preferredReference: SourceID? = nil
    ) async -> AlignmentAnalysisReport? {
        guard let plan = await plan(model: model, episode: episodeID, sources: sources, authorizations: authorizations, preferredReference: preferredReference) else {
            return nil
        }
        let coordinator = coordinator
        let environment = environment
        for spec in AlignmentAssetKinds.all { await coordinator.setAssetRevision(spec) }
        let registered = await coordinator.inputs.sources
        let eligibility = ContentEligibility(sources: sources, authorizations: authorizations, registered: registered)

        // 1. Probes, only for eligible placed sources.
        let admitted = plan.eligiblePlacedSources.compactMap { id in eligibility.admitted(id).map { (id, $0.source, $0.token) } }
        let probeResults = await boundedMap(admitted, limit: configuration.concurrency) { entry in
            let (id, source, token) = entry
            return await coordinator.run(PipelineSlots.sourceFacts(id), key: SourceProbe.key(source: id, token: token)) { () throws(AlignmentWorkFailure) -> Data in
                let facts = try await SourceProbe.run(source, token: token, environment: environment)
                do { return try SourceFacts.encode(facts) } catch { throw .encoding(String(describing: error)) }
            }
        }
        var facts: [SourceID: SourceFacts] = [:]
        var probes: [SourceID: PipelineJobResult] = [:]
        var sourceFailures: [SourceID: AlignmentWorkFailure] = [:]
        for (entry, result) in zip(admitted, probeResults) {
            probes[entry.0] = result
            if let failure = result.typedFailure {
                sourceFailures[entry.0] = failure
            } else if let payload = coordinator.store.payload(for: result.key) {
                do { facts[entry.0] = try SourceFacts.decode(payload) } catch { sourceFailures[entry.0] = .encoding(String(describing: error)) }
            } else {
                sourceFailures[entry.0] = .encoding("the published source facts are missing from the store")
            }
        }

        // 2. One analysis unit per epoch to analyze.
        var units: [AnalysisUnit] = []
        var epochFailures: [RecordingEpochID: AlignmentWorkFailure] = [:]
        if let reference = plan.reference {
            for planned in plan.epochs {
                guard case let .analyze(targetID) = planned.disposition else { continue }
                guard let referenceFacts = facts[reference.source], let referenceSource = eligibility.admitted(reference.source)?.source else {
                    epochFailures[planned.epoch] = sourceFailures[reference.source] ?? .sourceFactsUnavailable(reference.source)
                    continue
                }
                guard let targetFacts = facts[targetID], let targetSource = eligibility.admitted(targetID)?.source else {
                    epochFailures[planned.epoch] = sourceFailures[targetID] ?? .sourceFactsUnavailable(targetID)
                    continue
                }
                units.append(AnalysisUnit(
                    referenceChoice: reference, reference: referenceSource, referenceFacts: referenceFacts,
                    targetGroup: planned.group, targetEpoch: planned.epoch, target: targetSource, targetFacts: targetFacts,
                    configuration: configuration, chunkFrames: decoder.configuration.chunkFrames
                ))
            }
        }
        let expected = plan.epochs.filter {
            $0.group != plan.reference?.group && !$0.sources.isEmpty
        }
        let expectedGroups = Set(expected.map(\.group))
        if expectedGroups.count > 1 {
            for unit in units {
                if let missing = expected.first(where: { planned in
                    planned.group != unit.targetGroup && !units.contains(where: { $0.targetGroup == planned.group })
                }) {
                    epochFailures[unit.targetEpoch] = .cyclePeerUnavailable(missing.sources[0])
                }
            }
            units.removeAll { epochFailures[$0.targetEpoch] != nil }
        }
        let excerptBytes = units.reduce(0) { total, unit in
            total + AnalysisDecimator.outputCount(
                frames: Int64(unit.cycleTargetRange.count),
                factor: (try? AnalysisUnit.factor(unit.targetFacts.sampleRate, configuration.minimumAnalysisRate)) ?? 1
            ) * MemoryLayout<Float>.size
        }
        if units.count > 1 && excerptBytes > configuration.analysisMemoryBudgetBytes / 8 {
            for unit in units {
                epochFailures[unit.targetEpoch] = .memoryBudget(
                    requested: excerptBytes * 8, budget: configuration.analysisMemoryBudgetBytes
                )
            }
            units.removeAll()
        }
        let recipes = units.map { unit in unit.recipe(peers: units.filter { $0.targetEpoch != unit.targetEpoch }) }
        for recipe in Set(recipes) { await coordinator.setRecipe(recipe) }
        let cohort = units
        let cache: CycleExcerptCache? = cohort.count > 1 ? CycleExcerptCache() : nil
        let analysisResults = await boundedMap(units, limit: cache == nil ? configuration.concurrency : 1) { unit in
            let peers = cohort.filter { $0.targetEpoch != unit.targetEpoch }
            return await coordinator.run(PipelineSlots.analysis(unit.targetEpoch), key: unit.key(peers: peers)) { () throws(AlignmentWorkFailure) -> Data in
                try await unit.run(environment: environment, peers: peers, cache: cache, retainedBytes: cache == nil ? 0 : excerptBytes)
            }
        }
        var analyses: [RecordingEpochID: PipelineJobResult] = [:]
        var records: [RecordingEpochID: EpochAnalysisRecord] = [:]
        for (unit, result) in zip(units, analysisResults) {
            analyses[unit.targetEpoch] = result
            if let failure = result.typedFailure {
                epochFailures[unit.targetEpoch] = failure
            } else if let payload = coordinator.store.payload(for: result.key) {
                do { records[unit.targetEpoch] = try EpochAnalysisRecord.decode(payload) } catch {
                    epochFailures[unit.targetEpoch] = .encoding(String(describing: error))
                }
            } else {
                epochFailures[unit.targetEpoch] = .encoding("the published analysis is missing from the store")
            }
        }
        if expectedGroups.count > 1, let failed = units.first(where: { unit in
            epochFailures[unit.targetEpoch] != nil
                && !units.contains(where: { peer in
                    peer.targetGroup == unit.targetGroup && peer.targetEpoch != unit.targetEpoch
                        && records[peer.targetEpoch] != nil
                })
        }) {
            if let failure = epochFailures[failed.targetEpoch] {
                sourceFailures[failed.target.id] = failure
            }
            for unit in units where unit.targetEpoch != failed.targetEpoch {
                records[unit.targetEpoch] = nil
                epochFailures[unit.targetEpoch] = .cyclePeerUnavailable(failed.target.id)
            }
        }
        return AlignmentAnalysisReport(
            plan: plan, facts: facts, probes: probes, analyses: analyses, records: records,
            sourceFailures: sourceFailures, epochFailures: epochFailures,
            referenceRevision: model.episode(episodeID)?.alignment?.acceptedRevision, references: [:],
            speakerAssignments: nil
        )
    }

    /// Metadata-only candidate pairs for the selected epoch. Recorded mono observations can resolve
    /// its sole channel; multichannel recordings still require an explicit speaker channel.
    public func speakerMatches(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        sources: [AlignmentSource], targetEpoch: RecordingEpochID
    ) async -> [SpeakerMatchOption] {
        guard let episode = model.episode(episodeID),
              let snapshot = await inspect(model: model, episode: episodeID, sources: sources)
        else { return [] }
        return AlignmentPlanner.speakerMatches(
            episode: episode, plan: snapshot.plan, accepted: snapshot.acceptedMap, targetEpoch: targetEpoch
        )
    }

    /// Analyzes just the selected speaker's assigned channels. A previously aligned recorder can
    /// serve as reference without moving it: only the target group's clock is proposed for review.
    public func analyzeSpeaker(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        sources: [AlignmentSource], authorizations: [ContentWorkAuthorization],
        targetEpoch: RecordingEpochID, speaker: SpeakerID,
        referenceSource: SourceID? = nil, targetSource: SourceID? = nil, quickMatch: Bool = false
    ) async throws -> AlignmentAnalysisReport {
        let base = try await prepareManual(
            model: model, episode: episodeID, sources: sources, authorizations: authorizations
        )
        return try await analyzeSpeaker(
            model: model, episode: episodeID, sources: sources, authorizations: authorizations,
            targetEpoch: targetEpoch, speaker: speaker, referenceSource: referenceSource,
            targetSource: targetSource, base: base, quickMatch: quickMatch
        )
    }

    /// One coherent report for every eligible recorder epoch. Each epoch uses an explicitly assigned
    /// shared speaker/channel pair; absent matches remain unresolved rather than using mixed-channel audio.
    public func analyzeTracks(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        sources: [AlignmentSource], authorizations: [ContentWorkAuthorization]
    ) async throws -> AlignmentAnalysisReport {
        try Task.checkCancellation()
        guard let episode = model.episode(episodeID),
              let initialPlan = await plan(
                model: model, episode: episodeID, sources: sources, authorizations: authorizations,
                preferredRecorderGroup: episode.preferredAlignmentReferenceGroupID
              ) else {
            throw AlignmentAcceptanceError.episodeNotFound(episodeID)
        }
        guard initialPlan.reference != nil else {
            if let selected = episode.preferredAlignmentReferenceGroupID,
               let group = episode.recorderGroup(selected) {
                throw AlignmentAcceptanceError.invalidMap(
                    "\(group.name) is selected as the next timing reference, but none of its recordings is eligible. Check recording access, authorization, and recording segments in Recordings & Speakers."
                )
            }
            return AlignmentAnalysisReport(
                plan: initialPlan, facts: [:], probes: [:], analyses: [:], records: [:],
                sourceFailures: [:], epochFailures: [:],
                referenceRevision: episode.alignment?.acceptedRevision, references: [:],
                speakerAssignments: episode.speakerAssignments
            )
        }
        let base = try await prepareManual(
            model: model, episode: episodeID, sources: sources, authorizations: authorizations,
            preferredRecorderGroup: episode.preferredAlignmentReferenceGroupID
        )
        let accepted = episode.alignment?.acceptedRevision == nil
            ? nil : try await admittedMap(model: model, episode: episodeID)
        let replacingReference = accepted.map {
            base.plan.reference?.group != $0.map.reference.group
                || base.plan.reference?.epoch != $0.map.reference.epoch
                || base.plan.reference?.occurrence != $0.map.reference.occurrence
        } ?? false
        var analyses: [RecordingEpochID: PipelineJobResult] = [:]
        var records: [RecordingEpochID: EpochAnalysisRecord] = [:]
        var failures: [RecordingEpochID: AlignmentWorkFailure] = [:]
        var references: [RecordingEpochID: AlignmentReferenceChoice] = [:]
        var adaptiveRecords: [RecordingEpochID: AdaptiveAnalysisRecord] = [:]
        for epoch in base.plan.epochs {
            try Task.checkCancellation()
            guard case .analyze = epoch.disposition else { continue }
            let options = AlignmentPlanner.speakerMatches(
                episode: episode, plan: base.plan, accepted: replacingReference ? nil : accepted?.map,
                targetEpoch: epoch.epoch, replacingReference: replacingReference,
                channelCounts: base.facts.mapValues(\.channelCount)
            )
            guard let pair = options.first(where: {
                guard let reference = base.facts[$0.reference.source], let target = base.facts[$0.target] else { return false }
                return $0.referenceChannel < reference.channelCount && $0.targetChannel < target.channelCount
            }) else {
                failures[epoch.epoch] = .setupRequired(AlignmentPlanner.missingSpeakerMatchDetail(
                    episode: episode, plan: base.plan, targetEpoch: epoch.epoch,
                    channelCounts: base.facts.mapValues(\.channelCount)
                ))
                continue
            }
            do {
                let report = try await analyzeSpeaker(
                    model: model, episode: episodeID, sources: sources, authorizations: authorizations,
                    targetEpoch: epoch.epoch, speaker: pair.speaker,
                    referenceSource: pair.reference.source, targetSource: pair.target, base: base,
                    replacingReference: replacingReference
                )
                analyses.merge(report.analyses) { _, new in new }
                records.merge(report.records) { _, new in new }
                failures.merge(report.epochFailures) { _, new in new }
                references.merge(report.references) { _, new in new }
                if report.records[epoch.epoch]?.needsAdaptiveTiming == true {
                    adaptiveRecords[epoch.epoch] = try await analyzeAdaptiveSpeaker(
                        model: model, episode: episodeID, sources: sources, authorizations: authorizations,
                        targetEpoch: epoch.epoch, speaker: pair.speaker,
                        referenceSource: pair.reference.source, targetSource: pair.target,
                        initial: report, projectThroughAcceptedMap: !replacingReference
                    )
                }
            } catch AlignmentAcceptanceError.invalidMap(let reason) {
                failures[epoch.epoch] = .encoding(reason)
            }
        }
        try Task.checkCancellation()
        return AlignmentAnalysisReport(
            plan: base.plan, facts: base.facts, probes: base.probes, analyses: analyses, records: records,
            sourceFailures: base.sourceFailures, epochFailures: failures,
            referenceRevision: base.referenceRevision, references: references,
            speakerAssignments: episode.speakerAssignments, adaptiveRecords: adaptiveRecords
        )
    }

    private func analyzeSpeaker(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        sources: [AlignmentSource], authorizations: [ContentWorkAuthorization],
        targetEpoch: RecordingEpochID, speaker: SpeakerID,
        referenceSource: SourceID?, targetSource: SourceID?, base: AlignmentAnalysisReport,
        replacingReference: Bool = false, quickMatch: Bool = false
    ) async throws -> AlignmentAnalysisReport {
        guard let episode = model.episode(episodeID) else {
            throw AlignmentAcceptanceError.episodeNotFound(episodeID)
        }
        let admitted = ContentEligibility(
            sources: sources, authorizations: authorizations, registered: await coordinator.inputs.sources
        )
        let prior = episode.alignment?.acceptedRevision == nil
            ? nil : try await admittedMap(model: model, episode: episodeID)
        if replacingReference {
            guard base.plan.reference?.group == episode.preferredAlignmentReferenceGroupID else {
                throw AlignmentAcceptanceError.invalidMap("The selected timing reference changed. Run Align Tracks again.")
            }
        }
        let accepted = replacingReference ? nil : prior
        if let accepted {
            guard base.plan.reference?.group == accepted.map.reference.group,
                  base.plan.reference?.epoch == accepted.map.reference.epoch,
                  base.plan.reference?.occurrence == accepted.map.reference.occurrence
            else {
                throw AlignmentAcceptanceError.invalidMap("The original timeline reference is unavailable; its accepted timing cannot be revised.")
            }
        }
        let options = AlignmentPlanner.speakerMatches(
            episode: episode, plan: base.plan, accepted: accepted?.map, targetEpoch: targetEpoch,
            replacingReference: replacingReference, channelCounts: base.facts.mapValues(\.channelCount)
        )
        guard let option = options.first(where: {
            $0.speaker == speaker
                && (referenceSource == nil || $0.reference.source == referenceSource)
                && (targetSource == nil || $0.target == targetSource)
        }),
              let reference = admitted.admitted(option.reference.source)?.source,
              let target = admitted.admitted(option.target)?.source,
              let referenceFacts = base.facts[option.reference.source],
              let targetFacts = base.facts[option.target]
        else {
            throw AlignmentAcceptanceError.invalidMap(
                "No eligible, known-channel recording of this speaker is available in an already aligned recorder group."
            )
        }
        guard option.referenceChannel < referenceFacts.channelCount,
              option.targetChannel < targetFacts.channelCount else {
            throw AlignmentAcceptanceError.invalidMap("The speaker channel is outside the recording's decoded channel count. Check Setup.")
        }
        guard let targetGroup = base.plan.epoch(targetEpoch)?.group else {
            throw AlignmentAcceptanceError.unknownEpoch(targetEpoch)
        }
        let difference = Double(referenceFacts.frameCount) / Double(referenceFacts.sampleRate)
            - Double(targetFacts.frameCount) / Double(targetFacts.sampleRate)
        let locatorConfiguration = Self.speakerLocatorConfiguration(
            durationDifference: difference, base: configuration
        )
        let digest = accepted?.identity.digest
        func makeUnit(_ config: AlignmentPipelineConfiguration) -> AnalysisUnit {
            var unit = AnalysisUnit(
                referenceChoice: option.reference, reference: reference, referenceFacts: referenceFacts,
                targetGroup: targetGroup, targetEpoch: targetEpoch, target: target, targetFacts: targetFacts,
                configuration: config, chunkFrames: decoder.configuration.chunkFrames
            )
            unit.referenceChannel = option.referenceChannel
            unit.targetChannel = option.targetChannel
            unit.referenceMapDigest = digest
            unit.automatic = true
            unit.quickMatch = quickMatch
            return unit
        }
        func run(_ unit: AnalysisUnit) async -> (PipelineJobResult, EpochAnalysisRecord?) {
            await coordinator.setAssetRevision(AlignmentAssetKinds.analysis)
            await coordinator.setRecipe(unit.recipe)
            let result = await coordinator.run(
                PipelineSlots.analysis(targetEpoch), key: unit.key
            ) { () throws(AlignmentWorkFailure) -> Data in
                try await unit.run(environment: self.environment)
            }
            guard result.isAvailable, let payload = coordinator.store.payload(for: result.key),
                  let record = try? EpochAnalysisRecord.decode(payload)
            else { return (result, nil) }
            return (result, record)
        }
        let (result, initialRecord) = await run(makeUnit(locatorConfiguration))
        var record = initialRecord
        var failures: [RecordingEpochID: AlignmentWorkFailure] = [:]
        if let failure = result.typedFailure { failures[targetEpoch] = failure }
        if record == nil, failures[targetEpoch] == nil {
            failures[targetEpoch] = .encoding("the published speaker analysis is missing or unreadable")
        }
        if var matched = record, let accepted, matched.proposal != nil {
            matched = try Self.project(matched, through: accepted.map)
            record = matched
        }
        return AlignmentAnalysisReport(
            plan: base.plan, facts: base.facts, probes: base.probes,
            analyses: [targetEpoch: result], records: record.map { [targetEpoch: $0] } ?? [:],
            sourceFailures: base.sourceFailures, epochFailures: failures,
            referenceRevision: base.referenceRevision, references: [targetEpoch: option.reference],
            speakerAssignments: episode.speakerAssignments
        )
    }

    static func speakerLocatorConfiguration(
        durationDifference: Double, base: AlignmentPipelineConfiguration
    ) -> AlignmentPipelineConfiguration {
        let halfWidth = min(300, max(base.searchDeviationSeconds, Int(ceil(abs(durationDifference) / 2))))
        let center = max(-300, min(300, Int((durationDifference / 2).rounded())))
        return AlignmentPipelineConfiguration(
            concurrency: base.concurrency,
            analysisMemoryBudgetBytes: base.analysisMemoryBudgetBytes,
            targetExcerptSeconds: min(60, base.targetExcerptSeconds),
            searchDeviationSeconds: halfWidth,
            searchCenterSeconds: center,
            minimumAnalysisRate: base.minimumAnalysisRate,
            renderSegmentSeconds: base.renderSegmentSeconds,
            outputSettings: base.outputSettings
        )
    }

    private static func project(
        _ record: EpochAnalysisRecord, through map: AlignedTimelineMap
    ) throws -> EpochAnalysisRecord {
        guard var proposal = record.proposal,
              let group = map.groups.first(where: { $0.group == record.reference.group }),
              let mapping = group.epochs.first(where: { $0.epoch == record.reference.epoch })?.mapping,
              case let .mapped(segments, _) = mapping, segments.count == 1,
              let referenceSegment = segments.first,
              let placement = group.placements.first(where: {
                  $0.occurrence.source == record.reference.source
              }),
              let span = placement.spans.first(where: { $0.epoch == record.reference.epoch })
        else {
            throw AlignmentAcceptanceError.invalidMap("The matched speaker's reference has no continuous accepted timing.")
        }
        let sourceRate = Double(record.reference.sourceRate)
        let placementOffset = record.isQuickMatch ? span.groupClockOffset.approximateDouble : 0
        let refStart = max(
            referenceSegment.groupClockStart.approximateDouble,
            Double(span.startFrame) / sourceRate + span.groupClockOffset.approximateDouble
        ) - placementOffset
        let refEnd = min(
            referenceSegment.groupClockEnd.approximateDouble,
            Double(span.endFrame) / sourceRate + span.groupClockOffset.approximateDouble
        ) - placementOffset
        let raw = proposal.segment
        let a = raw.rateRatio.approximateDouble
        let b = raw.alignedOffset.approximateDouble
        let targetRate = Double(record.target.sourceRate)
        let startFrame = Int64(ceil(max(raw.groupClockStart.approximateDouble, (refStart - b) / a) * targetRate))
        let endFrame = Int64(floor(min(raw.groupClockEnd.approximateDouble, (refEnd - b) / a) * targetRate))
        let quickCenter = record.windows.first?.groupClockCenter
        guard record.isQuickMatch
            ? endFrame > startFrame && quickCenter.map({ (refStart..<refEnd).contains($0 + b) }) == true
            : endFrame - startFrame >= Int64(record.target.sourceRate) * 10 else {
            var abstained = record
            abstained.proposal = nil
            abstained.abstention = AbstentionRecord(
                reason: "insufficientCoverage",
                detail: "The shared speaker match lies outside the already aligned reference interval."
            )
            return abstained
        }
        let referenceRate = referenceSegment.rateRatio.approximateDouble
        let ratePPM = record.isQuickMatch ? 0 : (referenceRate * a - 1) * 1_000_000
        let shift = referenceRate * (b + placementOffset) + referenceSegment.alignedOffset.approximateDouble
            + (record.isQuickMatch ? (referenceRate - 1) * (quickCenter ?? 0) : 0)
        let (rate, offset) = try MapAcceptance.numeric(
            record.target.epoch,
            ppm: ratePPM, offsetSeconds: shift
        )
        do {
            proposal.segment = try AffineClockSegment(
                groupClockStart: ExactRational(startFrame, Int64(record.target.sourceRate)),
                groupClockEnd: ExactRational(endFrame, Int64(record.target.sourceRate)),
                rateRatio: rate, alignedOffset: offset
            )
        } catch {
            throw AlignmentAcceptanceError.invalidMap(String(describing: error))
        }
        proposal.ppm = (rate.approximateDouble - 1) * 1_000_000
        proposal.offsetAtCenterSeconds = offset.approximateDouble
            + (rate.approximateDouble - 1) * (Double(startFrame + endFrame) / (2 * targetRate))
        var projected = record
        projected.proposal = proposal
        return projected
    }

    /// The engineering state of every planned epoch (inspection spec §1.1–1.2). Analysis records whose keys
    /// went stale since the run are dropped (shown as pending, never as a current proposal).
    public func states(
        model: ShowDocumentModel, episode episodeID: EpisodeID, report: AlignmentAnalysisReport,
        reviewingAnalysis: Bool = false
    ) async -> [EpochAlignmentState] {
        let episode = model.episode(episodeID)
        let current = ((report.references.isEmpty
            || report.referenceRevision == episode?.alignment?.acceptedRevision)
            && (report.speakerAssignments == nil || report.speakerAssignments == episode?.speakerAssignments))
            ? await currentRecords(report) : [:]
        var accepted: (map: AlignedTimelineMap, revision: Int)?
        if let prior = Self.acceptedMap(model: model, episode: episodeID),
           let episode = model.episode(episodeID),
           let applicability = try? episode.applicability(ofMapRevision: prior.revision), applicability.isCurrent {
            accepted = prior
        }
        return AlignmentStateResolver.resolve(
            plan: report.plan, acceptedMap: reviewingAnalysis ? nil : accepted, analyses: current,
            epochFailures: report.epochFailures, sourceFailures: report.sourceFailures
        )
    }

    // MARK: Accept / apply

    /// Records the person's decisions as a new map revision (derived from the accepted one) and marks it
    /// accepted in the returned document value. The coordinator is NOT changed: persist `model` through the
    /// show document's ordered save first, then call `activate(_:)`.
    ///
    /// Provenance is chosen here, never supplied: the reference epoch is `.timelineReference`, decided epochs
    /// are `.manual(...)` (an accepted proposal is `manual(.acceptedAcousticProposal)`; a rejected one is
    /// `unsupported(.notAttempted)`). Undecided epochs carry only verified prior decisions, never
    /// unaccepted proposals; a prior clock approval is refused.
    public func accept(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        report: AlignmentAnalysisReport,
        decisions: [RecordingEpochID: EpochMapDecision],
        replacingAlignment: Bool = false,
        adaptiveSelections: [RecordingEpochID: Bool] = [:],
        sources: [AlignmentSource] = [],
        authorizations: [ContentWorkAuthorization] = []
    ) async throws(AlignmentAcceptanceError) -> AcceptedAlignment {
        guard let episode = model.episode(episodeID), report.plan.episode == episodeID else { throw .episodeNotFound(episodeID) }
        guard Set(adaptiveSelections.keys).isDisjoint(with: decisions.keys),
              adaptiveSelections.keys.allSatisfy({ report.adaptiveRecords[$0] != nil }) else {
            throw .invalidMap("Select either recorder timing or measured file-local timing for each recording segment.")
        }
        guard report.references.isEmpty || report.referenceRevision == episode.alignment?.acceptedRevision else {
            throw .invalidMap("The accepted timing changed since this speaker match. Analyze again.")
        }
        guard report.speakerAssignments == nil || report.speakerAssignments == episode.speakerAssignments else {
            throw .invalidMap("Speaker channel assignments changed since this match. Analyze again.")
        }
        if replacingAlignment {
            guard report.referenceRevision == episode.alignment?.acceptedRevision else {
                throw .invalidMap("The accepted timing changed. Run Align Tracks again.")
            }
            if let selected = episode.preferredAlignmentReferenceGroupID,
               report.plan.reference?.group != selected {
                throw .invalidMap("The selected timing reference changed. Run Align Tracks again.")
            }
        }
        if await coordinator.isShutdown { throw .coordinatorShutDown }
        let inputs = await coordinator.inputs
        // A plan or facts that no longer describe the episode are stale: never filtered, never accepted.
        let changes = MapDependencies.analysisChanges(
            plan: report.plan, facts: report.facts, episode: episode, registered: inputs.sources, format: inputs.format
        )
        guard changes.isEmpty else { throw .analysisStale(changes) }
        let facts = report.facts
        let analyses = await currentRecords(report)

        var prior: AlignedTimelineMap?
        let priorRevision = episode.alignment?.acceptedRevision
        if let priorRevision {
            do throws(MapHistoryError) {
                prior = try model.timeMap(revision: priorRevision, in: episodeID)
            } catch {
                throw .priorMapUnreadable(error)
            }
            if let prior,
               report.plan.reference?.group != prior.reference.group
                || report.plan.reference?.epoch != prior.reference.epoch
                || report.plan.reference?.occurrence != prior.reference.occurrence {
                guard replacingAlignment,
                      report.plan.reference?.group == episode.preferredAlignmentReferenceGroupID else {
                    throw .invalidMap("Changing the timeline reference requires selecting a recorder and accepting replacement alignment.")
                }
            }
        }
        let priorIsCurrent: Bool
        if let prior, let priorRevision, let version = episode.alignment?.map(revision: priorRevision) {
            priorIsCurrent = MapDependencies.verify(
                version: version, map: prior, episode: episode, registered: inputs.sources, format: inputs.format
            ).isEmpty
        } else {
            priorIsCurrent = false
        }
        let currentAnalyses = Dictionary(uniqueKeysWithValues: analyses.keys.compactMap { epoch in
            report.analyses[epoch].map { (epoch, $0.key.digest) }
        })
        let priorAcceptedProposals = priorRevision.flatMap { episode.alignment?.map(revision: $0) }
            .map(MapDependencies.acceptedProposals) ?? [:]
        let keepsReference = prior.map {
            report.plan.reference?.group == $0.reference.group
                && report.plan.reference?.epoch == $0.reference.epoch
                && report.plan.reference?.occurrence == $0.reference.occurrence
        } ?? false
        let decisionAnalyses = replacingAlignment
            ? currentAnalyses.filter { decisions[$0.key] != nil } : currentAnalyses
        let built = try MapAcceptance.build(
            plan: report.plan, facts: facts, analyses: analyses, decisions: decisions,
            prior: !replacingAlignment || keepsReference ? prior : nil,
            priorIsCurrent: priorIsCurrent && (!replacingAlignment || keepsReference),
            priorAcceptedProposals: priorAcceptedProposals,
            currentAnalyses: decisionAnalyses,
            analysisReferences: report.references
        )
        var corrections = episode.alignment?.acceptedMap?.sourceCorrections ?? []
        for (epoch, includeEstimated) in adaptiveSelections.sorted(by: { $0.key.description < $1.key.description }) {
            guard let record = report.adaptiveRecords[epoch] else {
                throw .invalidMap("Adaptive timing is missing. Run Align Tracks again.")
            }
            do {
                let correction = try await adaptiveCorrection(
                    model: model, episode: episodeID, record: record, sources: sources,
                    authorizations: authorizations, facts: facts, map: built.map,
                    includeEstimated: includeEstimated
                )
                corrections.removeAll { $0.source == correction.source }
                corrections.append(correction)
            } catch let error as AlignmentAcceptanceError {
                throw error
            } catch {
                throw .invalidMap("Adaptive timing could not be verified: \(error)")
            }
        }
        let selectedSources = Set(adaptiveSelections.keys.compactMap { report.adaptiveRecords[$0]?.target.source })
        let retainedCorrections = corrections.filter { !selectedSources.contains($0.source) }
        if !retainedCorrections.isEmpty {
            guard keepsReference, priorIsCurrent, let prior else {
                throw .invalidMap("Reset confirmed dynamic timing before changing its recorder or timing reference.")
            }
            try Self.verifyRetainedCorrections(retainedCorrections, prior: prior, revised: built.map)
        }
        guard corrections.allSatisfy({ correction in
            !corrections.contains { $0.source == correction.reference }
        }) else {
            throw .invalidMap("Use an unchanged reference, not another adaptively corrected file.")
        }
        let acceptedProposals: [String: String] = Dictionary(uniqueKeysWithValues:
            built.map.groups.flatMap(\.epochs).compactMap { epoch -> (String, String)? in
                guard case let .mapped(_, .manual(correction)) = epoch.mapping,
                      correction.basis == .acceptedAcousticProposal
                else { return nil }
                let key = decisionAnalyses[epoch.epoch] ?? (
                    priorIsCurrent
                        && prior?.groups.flatMap(\.epochs).first(where: {
                            $0.epoch == epoch.epoch
                        })?.mapping == epoch.mapping
                        ? priorAcceptedProposals[epoch.epoch.description] : nil
                )
                guard let key else { return nil }
                return (epoch.epoch.description, key)
            }
        )
        let tokens = Dictionary(uniqueKeysWithValues: facts.map { ($0.key, $0.value.revisionToken) })
        guard let dependencies = MapDependencies.digest(
            map: built.map, tokens: tokens, format: inputs.format, corrections: corrections
        ) else {
            throw .analysisStale([.dependenciesMissing])
        }
        let base = AcceptanceLedger.Snapshot(alignment: episode.alignment)
        let accepted: ShowDocumentModel
        let revision: MapRevisionReference
        let version: TimeMapVersion
        do throws(MapHistoryError) {
            let recorded: ShowDocumentModel
            (recorded, revision) = try model.recordingMap(
                built.map, in: episodeID,
                inputs: EmbeddedTimeMapCodec.usedSources(built.map, corrections: corrections).map {
                    TimeMapSourceInput(sourceID: $0, formatInterpretationVersion: inputs.format.interpretationVersion)
                },
                recipe: MapDependencies.recipe(digest: dependencies, format: inputs.format, acceptedProposals: acceptedProposals),
                derivedFrom: priorRevision, sourceCorrections: corrections.isEmpty ? nil : corrections
            )
            accepted = try recorded.acceptingMap(revision: revision.revision, in: episodeID)
            guard let updated = accepted.episode(episodeID), let recordedVersion = updated.alignment?.map(revision: revision.revision) else {
                throw MapHistoryError.episodeNotFound(episodeID)
            }
            let applicability = try updated.applicability(ofMapRevision: revision.revision)
            guard applicability.isCurrent else {
                throw MapHistoryError.invalidMap("the episode changed since the analysis: \(applicability.staleness)")
            }
            version = recordedVersion
        } catch {
            throw .history(error)
        }
        let identity: AcceptedMapIdentity
        do { identity = try mapIdentity(revision: revision, version: version, map: built.map, registered: inputs.sources) } catch {
            throw .invalidMap(String(describing: error))
        }
        let result = AcceptanceLedger.Snapshot(alignment: accepted.episode(episodeID)?.alignment)
        let token = try await ledger.issue(episode: episodeID, base: base, result: result)
        return AcceptedAlignment(
            model: accepted, revision: revision, map: built.map, sourcesOutsideCoverage: built.outsideCoverage,
            identity: identity, token: token, base: base,
            result: result
        )
    }

    /// Revises the current accepted map without requiring a fresh analysis run. This is the path for manual
    /// numeric/anchor edits, proposal rejection and edits after reopening a show. The existing occurrence
    /// placements and all untouched epoch mappings are preserved exactly.
    public func reviseAcceptedMap(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        decisions: [RecordingEpochID: EpochMapDecision]
    ) async throws(AlignmentAcceptanceError) -> AcceptedAlignment {
        guard let episode = model.episode(episodeID) else { throw .episodeNotFound(episodeID) }
        guard let priorRevision = episode.alignment?.acceptedRevision else { throw .noReference }
        guard let priorVersion = episode.alignment?.map(revision: priorRevision) else {
            throw .history(.mapNotFound(revision: priorRevision))
        }
        let prior: AlignedTimelineMap
        do throws(MapHistoryError) {
            prior = try model.timeMap(revision: priorRevision, in: episodeID)
        } catch {
            throw .priorMapUnreadable(error)
        }
        try await verifyPriorRevision(
            version: priorVersion, map: prior, episode: episode
        )
        let mappedEpochs = Set(prior.groups.flatMap { $0.epochs.map(\.epoch) })
        for epoch in decisions.keys where !mappedEpochs.contains(epoch) {
            throw .unknownEpoch(epoch)
        }

        let groups = try prior.groups.map { group throws(AlignmentAcceptanceError) in
            let epochs = try group.epochs.map { epoch throws(AlignmentAcceptanceError) in
                guard let decision = decisions[epoch.epoch] else { return epoch }
                return EpochClockMap(
                    epoch: epoch.epoch,
                    mapping: try Self.revisedMapping(
                        decision, epoch: epoch.epoch, current: epoch.mapping,
                        range: Self.groupClockRange(epoch: epoch.epoch, placements: group.placements),
                        placements: group.placements
                    )
                )
            }
            do throws(TimeMapError) {
                return try GroupTimeMap(
                    group: group.group, reference: group.reference,
                    epochs: epochs, placements: group.placements
                )
            } catch {
                throw .invalidMap(String(describing: error))
            }
        }
        let revised: AlignedTimelineMap
        do throws(TimeMapError) {
            revised = try AlignedTimelineMap(reference: prior.reference, groups: groups)
        } catch {
            throw .invalidMap(String(describing: error))
        }
        return try await record(
            map: revised, model: model, episode: episodeID, derivedFrom: priorRevision
        )
    }

    /// Translates every supported segment in one recorder group by the same exact offset.
    /// Unsupported epochs and occurrence spans (including gaps) remain unchanged.
    public func shiftAcceptedGroup(
        model: ShowDocumentModel, episode episodeID: EpisodeID,
        group groupID: RecorderGroupID, microseconds: Int64
    ) async throws(AlignmentAcceptanceError) -> AcceptedAlignment {
        guard let episode = model.episode(episodeID),
              let revision = episode.alignment?.acceptedRevision,
              let version = episode.alignment?.map(revision: revision)
        else { throw .noReference }
        let prior: AlignedTimelineMap
        do throws(MapHistoryError) {
            prior = try model.timeMap(revision: revision, in: episodeID)
        } catch { throw .priorMapUnreadable(error) }
        try await verifyPriorRevision(version: version, map: prior, episode: episode)
        guard groupID != prior.reference.group,
              prior.groups.contains(where: { $0.group == groupID }),
              microseconds != 0
        else { throw .invalidMap("Choose a non-reference recorder group and a non-zero move.") }
        guard prior.groups.first(where: { $0.group == groupID })?.epochs.contains(where: {
            if case .mapped = $0.mapping { return true }
            return false
        }) == true else {
            throw .invalidMap("Place at least one recording segment in this recorder group before moving it.")
        }
        let delta: ExactRational
        do { delta = try ExactRational(numerator: Int128(microseconds), denominator: 1_000_000) }
        catch { throw .invalidMap(String(describing: error)) }
        do {
            let groups = try prior.groups.map { group in
                guard group.group == groupID else { return group }
                let epochs = try group.epochs.map { epoch in
                    guard case let .mapped(segments, provenance) = epoch.mapping else { return epoch }
                    let shifted = try segments.map {
                        try AffineClockSegment(
                            groupClockStart: $0.groupClockStart,
                            groupClockEnd: $0.groupClockEnd,
                            rateRatio: $0.rateRatio,
                            alignedOffset: $0.alignedOffset.adding(delta)
                        )
                    }
                    let correction: ManualCorrection
                    if case let .manual(existing) = provenance,
                       let anchors = AlignmentAnchorNote.decode(existing.note) {
                        let shiftedAnchors = anchors.map {
                                AlignmentAnchor(
                                    sourceSeconds: $0.sourceSeconds,
                                    alignedSeconds: $0.alignedSeconds + Double(microseconds) / 1_000_000
                                )
                            }
                        correction = ManualCorrection(
                            basis: existing.basis == .anchors ? .anchors : .numericEntry,
                            note: AlignmentAnchorNote.source(in: existing.note).map {
                                AlignmentAnchorNote.encode(shiftedAnchors, source: $0)
                            } ?? AlignmentAnchorNote.encode(shiftedAnchors)
                        )
                    } else {
                        correction = ManualCorrection(basis: .numericEntry, note: "Recorder group moved by the user.")
                    }
                    return EpochClockMap(
                        epoch: epoch.epoch,
                        mapping: .mapped(segments: shifted, provenance: .manual(correction))
                    )
                }
                return try GroupTimeMap(
                    group: group.group, reference: group.reference, epochs: epochs, placements: group.placements
                )
            }
            return try await record(
                map: AlignedTimelineMap(reference: prior.reference, groups: groups),
                model: model, episode: episodeID, derivedFrom: revision
            )
        } catch let error as AlignmentAcceptanceError { throw error }
        catch { throw .invalidMap(String(describing: error)) }
    }

    /// Splits one persisted occurrence placement at `frame`, starts `newEpoch`, and records the result as a
    /// new accepted revision. The new epoch is unsupported until the person times it; the old epoch keeps
    /// only the segment before the split.
    public func splitAcceptedOccurrence(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        group groupID: RecorderGroupID,
        source sourceID: SourceID,
        epoch epochID: RecordingEpochID,
        frame: Int64,
        newEpoch: RecordingEpochID
    ) async throws(AlignmentAcceptanceError) -> AcceptedAlignment {
        guard let episode = model.episode(episodeID) else { throw .episodeNotFound(episodeID) }
        guard let priorRevision = episode.alignment?.acceptedRevision else { throw .noReference }
        guard let priorVersion = episode.alignment?.map(revision: priorRevision) else {
            throw .history(.mapNotFound(revision: priorRevision))
        }
        let prior: AlignedTimelineMap
        do throws(MapHistoryError) {
            prior = try model.timeMap(revision: priorRevision, in: episodeID)
        } catch {
            throw .priorMapUnreadable(error)
        }
        try await verifyPriorRevision(
            version: priorVersion, map: prior, episode: episode
        )

        var changed = false
        let groups = try prior.groups.map { group throws(AlignmentAcceptanceError) in
            guard group.group == groupID else { return group }
            var placements = group.placements
            guard let placementIndex = placements.firstIndex(where: { $0.occurrence.source == sourceID }),
                  let spanIndex = placements[placementIndex].spans.firstIndex(where: {
                      $0.epoch == epochID && frame > $0.startFrame && frame < $0.endFrame
                  })
            else { throw .invalidMap("the selected anchor is not inside the selected recording segment") }
            let placement = placements[placementIndex]
            let span = placement.spans[spanIndex]
            let rate = Int128(placement.occurrence.nominalRate.framesPerSecond)
            let newOffset: ExactRational
            do throws(TimeMapError) {
                newOffset = try ExactRational(numerator: -Int128(frame), denominator: rate)
            } catch {
                throw .invalidMap(String(describing: error))
            }
            var spans = placement.spans
            spans.replaceSubrange(spanIndex...spanIndex, with: [
                EpochSpan(
                    startFrame: span.startFrame, endFrame: frame,
                    epoch: span.epoch, groupClockOffset: span.groupClockOffset
                ),
                EpochSpan(
                    startFrame: frame, endFrame: span.endFrame,
                    epoch: newEpoch, groupClockOffset: newOffset
                ),
            ])
            placements[placementIndex] = OccurrencePlacement(
                occurrence: placement.occurrence, spans: spans
            )

            var epochs = group.epochs
            guard let oldIndex = epochs.firstIndex(where: { $0.epoch == epochID }) else {
                throw .invalidMap("the selected recording segment is absent from the accepted map")
            }
            epochs[oldIndex] = EpochClockMap(
                epoch: epochID,
                mapping: try Self.mapping(
                    epochs[oldIndex].mapping,
                    endingAt: Self.groupClockBoundary(frame: frame, span: span, rate: rate)
                )
            )
            epochs.append(EpochClockMap(epoch: newEpoch, mapping: .unsupported(.notAttempted)))
            changed = true
            do throws(TimeMapError) {
                return try GroupTimeMap(
                    group: group.group, reference: group.reference,
                    epochs: epochs, placements: placements
                )
            } catch {
                throw .invalidMap(String(describing: error))
            }
        }
        guard changed else { throw .invalidMap("the selected recorder group is absent from the accepted map") }
        let revised: AlignedTimelineMap
        do throws(TimeMapError) {
            revised = try AlignedTimelineMap(reference: prior.reference, groups: groups)
        } catch {
            throw .invalidMap(String(describing: error))
        }
        return try await record(
            map: revised, model: model, episode: episodeID, derivedFrom: priorRevision
        )
    }

    /// Makes the coordinator publish for `accepted`'s exact map content: everything derived from any other
    /// map (another revision, or another map with the same revision number) becomes stale and late results
    /// for it are discarded. Call after the document is saved. Refused when a later acceptance superseded
    /// this one, when the episode's alignment changed since its snapshot, or when its sources, format or
    /// placements changed since it was accepted. Activations are serialized. Retrying an exact ready identity
    /// leaves it published so concurrent readers never see a redundant publication's transient running state.
    public func activate(_ accepted: AcceptedAlignment) async throws(AlignmentAcceptanceError) {
        await activation.lock()
        var failure: AlignmentAcceptanceError?
        do throws(AlignmentAcceptanceError) { try await activateSerialized(accepted) } catch { failure = error }
        await activation.unlock()
        if let failure { throw failure }
    }

    private func activateSerialized(_ accepted: AcceptedAlignment) async throws(AlignmentAcceptanceError) {
        let episodeID = accepted.revision.episode
        guard let episode = accepted.model.episode(episodeID) else { throw .episodeNotFound(episodeID) }
        guard episode.alignment?.acceptedRevision == accepted.revision.revision,
              let version = episode.alignment?.map(revision: accepted.revision.revision)
        else {
            throw .history(.mapNotFound(revision: accepted.revision.revision))
        }
        // The document carries exactly the map this acceptance built.
        let map: AlignedTimelineMap
        do throws(MapHistoryError) { map = try accepted.model.timeMap(revision: accepted.revision.revision, in: episodeID) } catch { throw .history(error) }
        guard AcceptanceLedger.Snapshot(alignment: episode.alignment) == accepted.result, map == accepted.map else { throw .mapContentMismatch }
        if await coordinator.isShutdown { throw .coordinatorShutDown }
        let inputs = await coordinator.inputs
        let changes = MapDependencies.verify(version: version, map: map, episode: episode, registered: inputs.sources, format: inputs.format)
        guard changes.isEmpty else { throw .analysisStale(changes) }
        // The same content, keyed on the same (current) source revisions it was accepted against.
        guard (try? mapIdentity(revision: accepted.revision, version: version, map: map, registered: inputs.sources)) == accepted.identity
        else { throw .mapContentMismatch }
        try await ledger.activate(episode: episodeID, token: accepted.token, base: accepted.base, result: accepted.result)

        let identity = accepted.identity
        await coordinator.acceptMap(accepted.revision)
        await coordinator.setRecipe(identity.recipe)
        await coordinator.setAssetRevision(AlignmentAssetKinds.acceptedMapIdentity)
        if await coordinator.state(of: identity.slot) != .ready(identity.key) {
            let canonical = Data(identity.digest.utf8)
            let published = await coordinator.run(identity.slot, key: identity.key) { () throws(AlignmentWorkFailure) -> Data in canonical }
            guard published.isAvailable else {
                if await coordinator.isShutdown { throw .coordinatorShutDown }
                throw .invalidMap("the accepted map identity did not publish: \(published.outcome)")
            }
        }
    }

    /// Reconciles the coordinator with a coherently persisted document value. This is used after undo/redo
    /// as well as a new acceptance, so stale dependents reverse exactly with the document's accepted revision.
    public func activate(model: ShowDocumentModel, episode episodeID: EpisodeID) async throws(AlignmentAcceptanceError) {
        await activation.lock()
        var failure: AlignmentAcceptanceError?
        do throws(AlignmentAcceptanceError) {
            try await activatePersistedSerialized(model: model, episode: episodeID)
        } catch {
            failure = error
        }
        await activation.unlock()
        if let failure { throw failure }
    }

    private func activatePersistedSerialized(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID
    ) async throws(AlignmentAcceptanceError) {
        guard let episode = model.episode(episodeID) else { throw .episodeNotFound(episodeID) }
        if await coordinator.isShutdown { throw .coordinatorShutDown }
        guard let revision = episode.alignment?.acceptedRevision else {
            await coordinator.clearAcceptedMap(episode: episodeID)
            await ledger.reconcile(
                episode: episodeID,
                snapshot: AcceptanceLedger.Snapshot(alignment: episode.alignment)
            )
            return
        }
        let inputs = await coordinator.inputs
        let key = AcceptedMapContextCache.Key(episode: episode, inputs: inputs)
        let context: AcceptedMapContextCache.Context
        if let prepared = await mapContexts.context(for: key) {
            context = prepared
        } else {
            guard let applicability = try? episode.applicability(ofMapRevision: revision), applicability.isCurrent else {
                throw .history(.mapNotFound(revision: revision))
            }
            guard let version = episode.alignment?.map(revision: revision) else {
                throw .history(.mapNotFound(revision: revision))
            }
            let map: AlignedTimelineMap
            do throws(MapHistoryError) {
                map = try model.timeMap(revision: revision, in: episodeID)
            } catch {
                throw .history(error)
            }
            let changes = MapDependencies.verify(
                version: version, map: map, episode: episode, registered: inputs.sources, format: inputs.format
            )
            guard changes.isEmpty else { throw .analysisStale(changes) }
            let reference = MapRevisionReference(episode: episodeID, revision: revision)
            let identity: AcceptedMapIdentity
            do {
                identity = try mapIdentity(revision: reference, version: version, map: map, registered: inputs.sources)
            } catch {
                throw .invalidMap(String(describing: error))
            }
            context = .init(map: map, revision: reference, identity: identity)
            await mapContexts.retain(context, for: key)
        }
        let reference = context.revision
        let identity = context.identity
        await coordinator.acceptMap(reference)
        await coordinator.setRecipe(identity.recipe)
        await coordinator.setAssetRevision(AlignmentAssetKinds.acceptedMapIdentity)
        if await coordinator.state(of: identity.slot) != .ready(identity.key) {
            let canonical = Data(identity.digest.utf8)
            let published = await coordinator.run(
                identity.slot,
                key: identity.key
            ) { () throws(AlignmentWorkFailure) -> Data in canonical }
            guard published.isAvailable else {
                if await coordinator.isShutdown { throw .coordinatorShutDown }
                throw .invalidMap("the restored map identity did not publish: \(published.outcome)")
            }
        }
        await coordinator.restoreCachedCurrentSlots()
        await ledger.reconcile(
            episode: episodeID,
            snapshot: AcceptanceLedger.Snapshot(alignment: episode.alignment)
        )
    }

    private func record(
        map: AlignedTimelineMap,
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        derivedFrom: Int
    ) async throws(AlignmentAcceptanceError) -> AcceptedAlignment {
        guard let episode = model.episode(episodeID),
              let priorVersion = episode.alignment?.map(revision: derivedFrom)
        else { throw .episodeNotFound(episodeID) }
        let corrections = priorVersion.sourceCorrections ?? []
        if await coordinator.isShutdown { throw .coordinatorShutDown }
        let inputs = await coordinator.inputs
        guard let dependencies = MapDependencies.digest(
            map: map, tokens: inputs.sources, format: inputs.format, corrections: corrections
        ) else {
            throw .analysisStale([.dependenciesMissing])
        }
        let base = AcceptanceLedger.Snapshot(alignment: episode.alignment)
        let accepted: ShowDocumentModel
        let revision: MapRevisionReference
        let version: TimeMapVersion
        let priorMap: AlignedTimelineMap
        do throws(MapHistoryError) {
            priorMap = try model.timeMap(revision: derivedFrom, in: episodeID)
        } catch {
            throw .priorMapUnreadable(error)
        }
        try Self.verifyRetainedCorrections(corrections, prior: priorMap, revised: map)
        let previous = MapDependencies.acceptedProposals(priorVersion)
        let unchangedProposals = Dictionary(uniqueKeysWithValues: map.groups.flatMap(\.epochs).compactMap {
            epoch -> (String, String)? in
            guard case let .mapped(_, .manual(correction)) = epoch.mapping,
                  correction.basis == .acceptedAcousticProposal,
                  let old = priorMap.groups.flatMap(\.epochs).first(where: { $0.epoch == epoch.epoch }),
                  old.mapping == epoch.mapping,
                  let key = previous[epoch.epoch.description]
            else { return nil }
            return (epoch.epoch.description, key)
        })
        do throws(MapHistoryError) {
            let recorded: ShowDocumentModel
            (recorded, revision) = try model.recordingMap(
                map, in: episodeID, inputs: priorVersion.inputs.sources,
                recipe: MapDependencies.recipe(digest: dependencies, format: inputs.format, acceptedProposals: unchangedProposals),
                derivedFrom: derivedFrom, sourceCorrections: corrections.isEmpty ? nil : corrections
            )
            accepted = try recorded.acceptingMap(revision: revision.revision, in: episodeID)
            guard let updated = accepted.episode(episodeID),
                  let recordedVersion = updated.alignment?.map(revision: revision.revision),
                  try updated.applicability(ofMapRevision: revision.revision).isCurrent
            else {
                throw MapHistoryError.invalidMap("the episode changed while the map was revised")
            }
            version = recordedVersion
        } catch {
            throw .history(error)
        }
        let identity: AcceptedMapIdentity
        do {
            identity = try mapIdentity(
                revision: revision,
                version: version,
                map: map,
                registered: inputs.sources
            )
        } catch {
            throw .invalidMap(String(describing: error))
        }
        let result = AcceptanceLedger.Snapshot(alignment: accepted.episode(episodeID)?.alignment)
        let token = try await ledger.issue(episode: episodeID, base: base, result: result)
        return AcceptedAlignment(
            model: accepted,
            revision: revision,
            map: map,
            sourcesOutsideCoverage: [],
            identity: identity,
            token: token,
            base: base,
            result: result
        )
    }

    private static func verifyRetainedCorrections(
        _ corrections: [SourceTimingCorrection], prior: AlignedTimelineMap, revised: AlignedTimelineMap
    ) throws(AlignmentAcceptanceError) {
        for correction in corrections {
            guard prior.reference == revised.reference,
                  let group = prior.groups.first(where: { $0.group == correction.group }),
                  revised.groups.first(where: { $0.group == correction.group }) == group,
                  let reference = prior.groups.first(where: {
                      $0.placements.contains { $0.occurrence.source == correction.reference }
                  }),
                  revised.groups.first(where: { $0.group == reference.group }) == reference else {
                throw .invalidMap("Reset confirmed dynamic timing before changing its recorder or timing reference.")
            }
        }
    }

    private func verifyPriorRevision(
        version: TimeMapVersion,
        map: AlignedTimelineMap,
        episode: Episode
    ) async throws(AlignmentAcceptanceError) {
        if await coordinator.isShutdown { throw .coordinatorShutDown }
        let inputs = await coordinator.inputs
        let changes = MapDependencies.verify(
            version: version,
            map: map,
            episode: episode,
            registered: inputs.sources,
            format: inputs.format
        )
        guard changes.isEmpty else { throw .analysisStale(changes) }
    }

    private static func revisedMapping(
        _ decision: EpochMapDecision,
        epoch: RecordingEpochID,
        current: EpochClockMap.Mapping,
        range: (start: ExactRational, end: ExactRational)?,
        placements: [OccurrencePlacement]
    ) throws(AlignmentAcceptanceError) -> EpochClockMap.Mapping {
        switch decision {
        case .unmapped:
            return .unsupported(.notAttempted)
        case let .acceptProposal(note):
            guard case let .mapped(segments, .acousticConsistentProposal) = current else {
                throw .noCurrentProposal(epoch)
            }
            return .mapped(
                segments: segments,
                provenance: .manual(ManualCorrection(basis: .acceptedAcousticProposal, note: note))
            )
        case let .extendProposalToEpoch(note):
            guard let range,
                  case let .mapped(segments, .acousticConsistentProposal) = current,
                  let proposal = segments.first
            else {
                throw .noCurrentProposal(epoch)
            }
            return .mapped(
                segments: [try Self.segment(
                    range: range,
                    rate: proposal.rateRatio,
                    offset: proposal.alignedOffset
                )],
                provenance: .manual(ManualCorrection(
                    basis: .acceptedAcousticProposal,
                    note: MapAcceptance.extendedNote(note)
                ))
            )
        case .acceptProposalOffsetOnly:
            throw .noCurrentProposal(epoch)
        case let .numeric(ppm, offsetMilliseconds, note):
            guard let range else { throw .noPlaceableSource(epoch) }
            let (rate, offset) = try MapAcceptance.numeric(
                epoch, ppm: ppm, offsetSeconds: offsetMilliseconds / 1_000
            )
            return .mapped(
                segments: [try Self.segment(range: range, rate: rate, offset: offset)],
                provenance: .manual(ManualCorrection(basis: .numericEntry, note: note))
            )
        case let .anchors(anchors, note):
            guard let range else { throw .noPlaceableSource(epoch) }
            let groupAnchors = try Self.groupClockAnchors(
                anchors, source: nil, epoch: epoch, placements: placements
            )
            let (rate, offset) = try MapAcceptance.fit(epoch, anchors: groupAnchors)
            return .mapped(
                segments: [try Self.segment(range: range, rate: rate, offset: offset)],
                provenance: .manual(ManualCorrection(
                    basis: .anchors,
                    note: note.isEmpty ? AlignmentAnchorNote.encode(anchors) : note
                ))
            )
        case let .anchorsForSource(source, anchors, note):
            guard let range else { throw .noPlaceableSource(epoch) }
            let groupAnchors = try Self.groupClockAnchors(
                anchors, source: source, epoch: epoch, placements: placements
            )
            let (rate, offset) = try MapAcceptance.fit(epoch, anchors: groupAnchors)
            return .mapped(
                segments: [try Self.segment(range: range, rate: rate, offset: offset)],
                provenance: .manual(ManualCorrection(
                    basis: .anchors,
                    note: note.isEmpty ? AlignmentAnchorNote.encode(anchors, source: source) : note
                ))
            )
        }
    }

    static func groupClockAnchors(
        _ anchors: [AlignmentAnchor],
        source: SourceID?, epoch: RecordingEpochID,
        placements: [OccurrencePlacement]
    ) throws(AlignmentAcceptanceError) -> [AlignmentAnchor] {
        for placement in placements where source == nil || placement.occurrence.source == source {
            let sourceRate = Double(placement.occurrence.nominalRate.framesPerSecond)
            guard let span = placement.spans.first(where: { $0.epoch == epoch }) else { continue }
            let sourceStart = Double(span.startFrame) / sourceRate
            let sourceEnd = Double(span.endFrame) / sourceRate
            guard anchors.allSatisfy({
                $0.sourceSeconds >= sourceStart && $0.sourceSeconds < sourceEnd
            }) else { continue }
            let offset = span.groupClockOffset.approximateDouble
            return anchors.map {
                AlignmentAnchor(
                    sourceSeconds: $0.sourceSeconds + offset,
                    alignedSeconds: $0.alignedSeconds
                )
            }
        }
        throw .invalidAnchors(
            epoch,
            "every source-time anchor must lie inside one occurrence span of the selected recording segment"
        )
    }

    private static func groupClockRange(
        epoch: RecordingEpochID,
        placements: [OccurrencePlacement]
    ) -> (start: ExactRational, end: ExactRational)? {
        var start: ExactRational?
        var end: ExactRational?
        for placement in placements {
            let rate = Int128(placement.occurrence.nominalRate.framesPerSecond)
            for span in placement.spans where span.epoch == epoch {
                guard let lo = try? ExactRational(
                    numerator: Int128(span.startFrame), denominator: rate
                ).adding(span.groupClockOffset),
                let hi = try? ExactRational(
                    numerator: Int128(span.endFrame), denominator: rate
                ).adding(span.groupClockOffset)
                else { continue }
                if start == nil || lo < start! { start = lo }
                if end == nil || hi > end! { end = hi }
            }
        }
        guard let start, let end, end > start else { return nil }
        return (start, end)
    }

    private static func segment(
        range: (start: ExactRational, end: ExactRational),
        rate: ExactRational,
        offset: ExactRational
    ) throws(AlignmentAcceptanceError) -> AffineClockSegment {
        do throws(TimeMapError) {
            return try AffineClockSegment(
                groupClockStart: range.start, groupClockEnd: range.end,
                rateRatio: rate, alignedOffset: offset
            )
        } catch {
            throw .invalidMap(String(describing: error))
        }
    }

    private static func groupClockBoundary(
        frame: Int64,
        span: EpochSpan,
        rate: Int128
    ) throws(AlignmentAcceptanceError) -> ExactRational {
        do throws(TimeMapError) {
            return try ExactRational(
                numerator: Int128(frame), denominator: rate
            ).adding(span.groupClockOffset)
        } catch {
            throw .invalidMap(String(describing: error))
        }
    }

    private static func mapping(
        _ mapping: EpochClockMap.Mapping,
        endingAt end: ExactRational
    ) throws(AlignmentAcceptanceError) -> EpochClockMap.Mapping {
        switch mapping {
        case .unsupported:
            return mapping
        case let .mapped(segments, provenance):
            guard let first = segments.first, end > first.groupClockStart else {
                throw .invalidMap("the selected anchor leaves no frames in the original recording segment")
            }
            let kept = segments.prefix { $0.groupClockStart < end }.enumerated().map { index, segment in
                let segmentEnd = min(segment.groupClockEnd, end)
                return (index, segment, segmentEnd)
            }.filter { $0.2 > $0.1.groupClockStart }
            do throws(TimeMapError) {
                var shortened: [AffineClockSegment] = []
                for (_, segment, segmentEnd) in kept {
                    shortened.append(try AffineClockSegment(
                        groupClockStart: segment.groupClockStart,
                        groupClockEnd: segmentEnd,
                        rateRatio: segment.rateRatio,
                        alignedOffset: segment.alignedOffset
                    ))
                }
                return .mapped(
                    segments: shortened,
                    provenance: provenance.kind.isClockApproved
                        ? .manual(ManualCorrection(basis: .numericEntry, note: "Clock approval removed by epoch split."))
                        : provenance
                )
            } catch {
                throw .invalidMap(String(describing: error))
            }
        }
    }

    // MARK: Aligned assets

    /// Read-only admission for a bounded waveform or internal audition. Never opens source content.
    public func verifiedAcceptedMap(
        model: ShowDocumentModel, episode episodeID: EpisodeID
    ) async throws(AlignedAssetRefusal) -> AlignedTimelineMap {
        try await admittedMap(model: model, episode: episodeID).map
    }

    func admittedMap(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID
    ) async throws(AlignedAssetRefusal) -> (
        map: AlignedTimelineMap, revision: MapRevisionReference, identity: AcceptedMapIdentity
    ) {
        guard let episode = model.episode(episodeID) else { throw .episodeNotFound(episodeID) }
        guard let revisionNumber = episode.alignment?.acceptedRevision else { throw .noAcceptedMap }
        if await coordinator.isShutdown { throw .coordinatorShutDown }
        let currentInputs = await coordinator.inputs
        let active = currentInputs.acceptedMaps[episodeID]
        guard active == revisionNumber else { throw .acceptedMapNotActive(document: revisionNumber, coordinator: active) }
        let key = AcceptedMapContextCache.Key(episode: episode, inputs: currentInputs)
        let context: AcceptedMapContextCache.Context
        if let prepared = await mapContexts.context(for: key) {
            context = prepared
        } else {
            let map: AlignedTimelineMap
            let applicability: MapApplicability
            do throws(MapHistoryError) {
                applicability = try episode.applicability(ofMapRevision: revisionNumber)
                map = try model.timeMap(revision: revisionNumber, in: episodeID)
            } catch {
                throw .mapUnreadable(error)
            }
            guard applicability.isCurrent else { throw .mapNotApplicable(applicability.staleness) }
            let revision = MapRevisionReference(episode: episodeID, revision: revisionNumber)
            guard let version = episode.alignment?.map(revision: revisionNumber) else {
                throw .mapUnreadable(.mapNotFound(revision: revisionNumber))
            }
            let changes = MapDependencies.verify(
                version: version, map: map, episode: episode, registered: currentInputs.sources, format: currentInputs.format
            )
            guard changes.isEmpty else { throw .mapStale(changes) }
            guard let identity = try? mapIdentity(
                revision: revision, version: version, map: map, registered: currentInputs.sources
            ) else { throw .acceptedMapContentNotActive }
            context = .init(map: map, revision: revision, identity: identity)
            await mapContexts.retain(context, for: key)
        }
        // Even a matching pure calculation needs this live, exact-content publication check.
        guard await coordinator.state(of: context.identity.slot) == .ready(context.identity.key)
        else { throw .acceptedMapContentNotActive }
        return (context.map, context.revision, context.identity)
    }

    /// Streams the accepted map's aligned audio for every same-group channel into the derived store (app
    /// cache). Refuses unless the document's accepted revision is the coordinator's active one and still
    /// applies to the episode. Internal derived assets only; export stays blocked (M4).
    public func renderAlignedAssets(
        model: ShowDocumentModel,
        episode episodeID: EpisodeID,
        sources: [AlignmentSource],
        authorizations: [ContentWorkAuthorization]
    ) async throws(AlignedAssetRefusal) -> AlignedAssetReport {
        let admitted = try await admittedMap(model: model, episode: episodeID)
        let map = admitted.map
        let revision = admitted.revision
        let identity = admitted.identity
        for spec in AlignmentAssetKinds.all { await coordinator.setAssetRevision(spec) }
        let registered = await coordinator.inputs.sources
        let eligibility = ContentEligibility(sources: sources, authorizations: authorizations, registered: registered)

        var notRendered: [SourceID: NotRenderedReason] = [:]
        let corrections = model.episode(episodeID)?.alignment?.acceptedMap?.sourceCorrections ?? []
        let corrected = Set(corrections.map(\.source))
        var adaptive: [(SourceTimingCorrection, GroupRenderJob.Participant)] = []
        for correction in corrections {
            if let reason = eligibility.check(correction.source) {
                notRendered[correction.source] = .ineligible(reason)
                continue
            }
            guard let (source, token) = eligibility.admitted(correction.source),
                  let payload = coordinator.store.payload(for: SourceProbe.key(source: correction.source, token: token)),
                  let facts = try? SourceFacts.decode(payload), facts.revisionToken == token,
                  facts.sampleRate == correction.sourceRate, facts.frameCount == correction.sourceFrames,
                  facts.channelCount == correction.channelCount else {
                notRendered[correction.source] = .factsUnavailable
                continue
            }
            adaptive.append((correction, GroupRenderJob.Participant(source: source, facts: facts)))
        }
        var renderable: [(map: GroupTimeMap, participants: [GroupRenderJob.Participant])] = []
        for group in map.groups {
            var mapped = Set<RecordingEpochID>()
            for epoch in group.epochs {
                if case .mapped = epoch.mapping { mapped.insert(epoch.epoch) }
            }
            var participants: [GroupRenderJob.Participant] = []
            for placement in group.placements {
                let id = placement.occurrence.source
                if corrected.contains(id) { continue }
                if let unmapped = placement.spans.first(where: { !mapped.contains($0.epoch) }) {
                    notRendered[id] = .epochUnsupported(unmapped.epoch)
                    continue
                }
                if let reason = eligibility.check(id) {
                    notRendered[id] = .ineligible(reason)
                    continue
                }
                guard let (source, token) = eligibility.admitted(id),
                      let payload = coordinator.store.payload(for: SourceProbe.key(source: id, token: token)),
                      let facts = try? SourceFacts.decode(payload),
                      facts.revisionToken == token,
                      Int64(facts.sampleRate) == placement.occurrence.nominalRate.framesPerSecond,
                      facts.frameCount == placement.occurrence.frameCount
                else {
                    notRendered[id] = .factsUnavailable
                    continue
                }
                participants.append(GroupRenderJob.Participant(source: source, facts: facts))
            }
            if !participants.isEmpty { renderable.append((group, participants)) }
        }

        // One common output rate for the whole episode, from the probed interpretations alone (WW-050).
        let interpretations = renderable.flatMap { $0.participants.map(\.facts.interpretation) }
            + adaptive.map { $0.1.facts.interpretation }
        guard !interpretations.isEmpty else {
            return AlignedAssetReport(revision: revision, outputSettings: nil, groups: [], notRendered: notRendered)
        }
        let decision: OutputSettingsDecision
        do throws(OutputSettingsFailure) {
            decision = try OutputSettingsPolicy.decide(interpretations, configuration: configuration.outputSettings)
        } catch {
            throw .outputSettings(error)
        }
        let outputRate = decision.settings.sampleRate
        let nominalOutputRate: NominalRate
        do throws(TimeMapError) { nominalOutputRate = try NominalRate(Int64(outputRate)) } catch { throw .outputRateInvalid(outputRate) }

        var jobs: [GroupRenderJob] = []
        var failedGroups: [GroupRenderReport] = []
        for (group, participants) in renderable {
            let hull: Range<Int64>?
            do throws(AlignmentWorkFailure) {
                hull = try GroupRenderJob.hull(map: group, occurrences: participants.map(\.occurrence), outputRate: outputRate)
            } catch {
                var failed = GroupRenderReport(group: group.group, outputRate: outputRate, outputFrames: 0 ..< 0, segments: 0)
                failed.failure = error
                failedGroups.append(failed)
                continue
            }
            guard let hull, !hull.isEmpty else { continue }
            jobs.append(GroupRenderJob(
                episode: episodeID, revision: revision, identity: identity, map: group, nominalOutputRate: nominalOutputRate,
                participants: participants, outputFrames: hull,
                segmentFrames: Int64(configuration.renderSegmentSeconds) * Int64(outputRate),
                recipeBaseName: configuration.renderRecipeName
            ))
        }
        let environment = environment
        let renders = renders
        let reports = await boundedMap(jobs, limit: configuration.concurrency) { job in
            // Registered before any cursor opens, so shutdown() cancels and awaits it.
            await Self.tracked(renders, environment: environment) { await AlignedAssetRun.run(job, environment: environment) }
                ?? Self.canceledReport(job)
        }
        var combined = failedGroups + reports
        for (correction, participant) in adaptive {
            let report = await Self.tracked(renders, environment: environment) {
                await self.renderAdaptiveAssets(model: model, episode: episodeID, correction: correction,
                    participant: participant, identity: identity, outputRate: outputRate)
            } ?? GroupRenderReport(group: correction.group, outputRate: outputRate, outputFrames: 0..<0,
                                   segments: 0, failure: .canceled)
            if let index = combined.firstIndex(where: { $0.group == report.group }) {
                let previous = combined[index]
                var joined = GroupRenderReport(group: report.group, outputRate: outputRate,
                    outputFrames: min(previous.outputFrames.lowerBound, report.outputFrames.lowerBound)..<max(previous.outputFrames.upperBound, report.outputFrames.upperBound),
                    segments: previous.segments + report.segments)
                joined.segmentsRendered = previous.segmentsRendered + report.segmentsRendered
                joined.segmentsReused = previous.segmentsReused + report.segmentsReused
                joined.results = previous.results + report.results
                joined.failure = previous.failure ?? report.failure
                joined.peakStreamFrames = max(previous.peakStreamFrames, report.peakStreamFrames)
                joined.peakRenderWorkingSetBytes = max(previous.peakRenderWorkingSetBytes, report.peakRenderWorkingSetBytes)
                combined[index] = joined
            } else { combined.append(report) }
        }
        return AlignedAssetReport(revision: revision, outputSettings: decision, groups: combined, notRendered: notRendered)
    }

    // MARK: Helpers

    func mapIdentity(revision: MapRevisionReference, version: TimeMapVersion, map: AlignedTimelineMap, registered: [SourceID: String]) throws -> AcceptedMapIdentity {
        #if DEBUG
        hooks.didCalculateMapIdentity?()
        #endif
        let identity = try AcceptedMapIdentity(revision: revision, version: version, map: map, registered: registered)
        #if DEBUG
        if !hooks.mapIdentityKeysSources { return identity.withoutSources }
        #endif
        return identity
    }

    static func tracked<T: Sendable>(_ work: TrackedWork, environment: PipelineEnvironment, _ operation: @escaping @Sendable () async -> T) async -> T? {
        #if DEBUG
        guard environment.hooks.trackRenders else { return await operation() }
        #endif
        return await work.run(operation)
    }

    static func canceledReport(_ job: GroupRenderJob) -> GroupRenderReport {
        var report = GroupRenderReport(group: job.map.group, outputRate: job.outputRate, outputFrames: job.outputFrames, segments: job.segmentIndices.count)
        report.failure = .canceled
        return report
    }

    /// Analysis records whose keys the coordinator still considers current.
    func currentRecords(_ report: AlignmentAnalysisReport) async -> [RecordingEpochID: EpochAnalysisRecord] {
        var current: [RecordingEpochID: EpochAnalysisRecord] = [:]
        for (epoch, record) in report.records {
            guard let result = report.analyses[epoch] else { continue }
            if await coordinator.staleReasons(for: result.key).isEmpty { current[epoch] = record }
        }
        return current
    }

    static func acceptedMap(model: ShowDocumentModel, episode: EpisodeID) -> (map: AlignedTimelineMap, revision: Int)? {
        guard let revision = model.episode(episode)?.alignment?.acceptedRevision,
              let map = try? model.timeMap(revision: revision, in: episode)
        else { return nil }
        return (map, revision)
    }

    static func referenceSource(of map: AlignedTimelineMap) -> SourceID? {
        map.groups.lazy.flatMap(\.placements).first { $0.occurrence.id == map.reference.occurrence }?.occurrence.source
    }
}

extension PipelineJobResult {
    /// The typed reason this job produced nothing; `nil` when its result is available.
    var typedFailure: AlignmentWorkFailure? {
        switch outcome {
        case .published, .reused: nil
        case .canceled: .canceled
        case let .discardedStale(reasons): .staleInputs(reasons)
        case let .failed(detail): failure ?? .encoding(detail)
        }
    }
}
