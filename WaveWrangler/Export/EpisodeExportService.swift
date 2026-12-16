import Foundation
import Observation
import WWCommonEdit
import WWCore
import WWExport
import WWMix
import WWSources

/// Document-owned export backend. No live effect instance enters the offline job.
@MainActor @Observable
final class EpisodeExportService {
    enum State: Equatable {
        case idle, preparing, running, completed, canceled
        case failed(String)
    }
    private weak var document: ShowDocument?
    @ObservationIgnored private var job = ExportJob()
    @ObservationIgnored private var retryRuntime: AlignmentRuntime?
    private(set) var isRunning = false
    private(set) var progress = ExportJobProgress(phase: .idle, completedFrames: 0, totalFrames: 0)
    private(set) var lastResult: ExportJobResult?
    private(set) var state = State.idle
    private var cancellationRequested = false
    @ObservationIgnored private var accessRevision: DeviceAccessRevision?

    init(document: ShowDocument) { self.document = document }

    func cancel() async {
        cancellationRequested = true
        await job.cancel()
    }

    func releaseRetry() {
        guard !isRunning, retryRuntime != nil else { return }
        retryRuntime = nil
        job = ExportJob()
    }

    func retryPublication(to directory: URL) async throws -> ExportJobResult {
        guard let runtime = retryRuntime else { throw ExportFailure.invalidState }
        return try await perform(runtime: runtime) { document in
            self.state = .running
            return try await self.job.retryPublication(to: directory, protectedLocations: document.fileURL.map { [$0] } ?? [],
                                                       progress: self.reportProgress)
        }
    }

    private var reportProgress: ExportJob.Progress {
        { [weak self] value in await MainActor.run { self?.progress = value } }
    }

    private func perform(runtime: AlignmentRuntime,
                         operation: (ShowDocument) async throws -> ExportJobResult) async throws -> ExportJobResult {
        guard !isRunning, let document, !document.mixerTransactions.isClosed else {
            throw ExportFailure.invalidState
        }
        isRunning = true
        state = .preparing
        cancellationRequested = false
        defer { isRunning = false }
        progress = .init(phase: .preflight, completedFrames: 0, totalFrames: 0)
        do {
            // Capture fullStateForDocument, stop only this show's transports and retire live effects.
            try await document.mixerTransactions.barrier(replacingInstances: true, capturingAllLoadedState: true) {}
            try await runtime.productionRetirements.wait()
            try checkCancellation()
            let result = try await operation(document)
            retryRuntime = result.canRetryPublication ? runtime : nil
            lastResult = result
            state = result.succeeded ? .completed : result.problem?.kind == .canceled ? .canceled
                : .failed(result.problem?.message ?? "Export cleanup failed")
            return result
        } catch {
            if error is CancellationError {
                state = .canceled
                progress = .init(phase: .canceled, completedFrames: 0, totalFrames: 0)
            } else {
                state = .failed(EpisodeExportWording.error(error))
                progress = .init(phase: .failed, completedFrames: 0, totalFrames: 0)
            }
            throw error
        }
    }

    func run(episode id: EpisodeID, runtime: AlignmentRuntime, userSelectedDirectory: URL,
             deliveries: [EpisodeExportDelivery]) async throws -> ExportJobResult {
        guard !isRunning else { throw ExportFailure.invalidState }
        releaseRetry()
        lastResult = nil
        return try await perform(runtime: runtime) { document in
            let snapshot = document.store.residentModel
            let generation = document.store.modelGeneration
            guard snapshot.episode(id) != nil,
                  document.verifiedModel?.hasSameMediaInputs(as: snapshot, in: id) == true else {
                throw MixerFailure.staleDependencies
            }
            let program = try await runtime.playbackProgram(model: snapshot, episode: id)
            guard let frames = program.production.episodeFrames, !frames.isEmpty else {
                throw ExportFailure.invalidSettings("The episode has no resolved Episode Start/End range")
            }
            let recipe = try await runtime.mixerRecipe(model: snapshot, episode: id, programFrames: frames,
                                                       policy: .init(tail: .truncate), program: program)
            let metadata = try snapshot.resolvedPublication(for: id)
            let outputs = try deliveries.map { try ExportMetadataAdapter.delivery(metadata, selection: $0) }
            let request = try ExportJobRequest(userSelectedDirectory: userSelectedDirectory,
                protectedLocations: document.fileURL.map { [$0] } ?? [],
                productionFrames: frames, deliveries: outputs)
            let accessRevision = try await runtime.productionAccessRevision()
            let accessSnapshots = try await runtime.productionAccessSnapshots(recipe: recipe, showID: snapshot.show.id)
            guard try await runtime.productionAccessRevision() == accessRevision else {
                throw MixerFailure.staleDependencies
            }
            self.accessRevision = accessRevision
            let current: ExportJob.Currency = { [weak self, weak document] in
                guard let self, let document else { return false }
                let (valid, previousRevision) = await MainActor.run {
                    (!self.cancellationRequested && !document.mixerTransactions.isClosed
                        && document.store.modelGeneration == generation, self.accessRevision)
                }
                guard valid else { return false }
                let liveRevision = try await runtime.productionAccessRevision()
                if liveRevision != previousRevision {
                    // Unrelated shows may update the shared store without invalidating these grants.
                    guard try await runtime.productionAccessSnapshots(recipe: recipe, showID: snapshot.show.id) == accessSnapshots,
                          try await runtime.productionAccessRevision() == liveRevision else { return false }
                    await MainActor.run {
                        if self.accessRevision == previousRevision { self.accessRevision = liveRevision }
                    }
                }
                return await MainActor.run {
                    !self.cancellationRequested && !document.mixerTransactions.isClosed
                        && document.store.modelGeneration == generation
                        && self.accessRevision == liveRevision
                }
            }
            let validateSources: ExportJob.Currency = { [weak document] in
                guard try await current(), let document else { return false }
                guard await MainActor.run(body: {
                    document.verifiedModel?.hasSameMediaInputs(as: snapshot, in: id) == true
                }) else { return false }
                do {
                    try await runtime.validateProduction(recipe: recipe, model: snapshot)
                } catch MixerFailure.staleDependencies {
                    return false
                }
                return try await current()
            }
            try checkCancellation()
            state = .running
            return try await job.run(request, isCurrent: current, validateSources: validateSources, render: { sink in
                do {
                    try await runtime.renderProductionOffline(recipe: recipe, model: snapshot, isCurrent: current) { output in
                        try await sink(output.firstFrame, output.channels)
                    }
                } catch MixerFailure.staleDependencies {
                    throw ExportJobProblem(kind: .stale, message: "The document or source admission changed. Restart export.")
                }
            }, progress: reportProgress)
        }
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        if cancellationRequested { throw CancellationError() }
    }
}
