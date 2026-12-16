import Foundation

public enum ExportDither: Sendable, Equatable { case none, tpdf }

public struct ExportDelivery: Sendable, Equatable {
    public let filename: String
    public let settings: ExportSettings
    public let metadata: ExportMetadata
    public let dither: ExportDither
    public let normalization: ExportNormalization

    public init(filename: String, settings: ExportSettings, metadata: ExportMetadata = .init(),
                dither: ExportDither = .none, normalization: ExportNormalization = .off) throws {
        guard !filename.isEmpty, filename != ".", filename != "..",
              !filename.contains("/"), !filename.contains(":"), !filename.contains("\0"),
              filename.utf8.count <= 240,
              (filename as NSString).pathExtension.lowercased() == settings.codec.fileExtension else {
            throw ExportFailure.destination("Choose a single filename with the requested format's extension")
        }
        if dither == .tpdf {
            guard case .wave(let pcm) = settings.codec, pcm != .float32 else {
                throw ExportFailure.invalidSettings("TPDF dither is only available for integer WAV")
            }
        }
        try metadata.validate(for: settings.codec)
        _ = try normalization.targets(channels: settings.channels)
        self.filename = filename
        self.settings = settings
        self.metadata = metadata
        self.dither = dither
        self.normalization = normalization
    }
}

/// All destinations are new files in an explicitly user-selected folder. Existing entries are refused.
public struct ExportJobRequest: Sendable {
    public let directory: URL
    public let protectedLocations: [URL]
    public let productionFrames: Range<Int64>
    public let deliveries: [ExportDelivery]

    public init(userSelectedDirectory: URL, protectedLocations: [URL], productionFrames: Range<Int64>,
                deliveries: [ExportDelivery]) throws {
        guard userSelectedDirectory.isFileURL, !productionFrames.isEmpty,
              productionFrames.lowerBound >= -4_147_200_000, productionFrames.upperBound <= 4_147_200_000,
              !deliveries.isEmpty, deliveries.count <= 16,
              Set(deliveries.map { $0.filename.precomposedStringWithCanonicalMapping.lowercased() }).count
                == deliveries.count else {
            throw ExportFailure.invalidSettings("Expected a nonempty production range and 1...16 distinct delivery filenames")
        }
        directory = userSelectedDirectory
        self.protectedLocations = protectedLocations
        self.productionFrames = productionFrames
        self.deliveries = deliveries
    }
}

public struct PublishedExport: Sendable, Equatable {
    public let url: URL
    public let settings: ExportSettings
    public let inputFrames: Int64
    public let decodedFrames: Int64
    public let byteCount: Int64
    public let loudness: ExportLoudnessReport
}

public enum ExportJobPhase: Sendable, Equatable {
    case idle, preflight, rendering, converting(delivery: Int), verifying(delivery: Int), publishing, cleaning
    case measuring(delivery: Int), correcting(delivery: Int, attempt: Int)
    case completed, canceled, failed
}

public struct ExportJobProgress: Sendable, Equatable {
    public let phase: ExportJobPhase
    public let completedFrames: Int64
    public let totalFrames: Int64

    public init(phase: ExportJobPhase, completedFrames: Int64, totalFrames: Int64) {
        self.phase = phase
        self.completedFrames = completedFrames
        self.totalFrames = totalFrames
    }
}

public struct ExportJobProblem: Error, Sendable, Equatable {
    public enum Kind: Sendable { case canceled, stale, rendering, encoding, destination, cleanup }
    public let kind: Kind
    public let message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }
}

public struct ExportJobResult: Sendable {
    public let published: [PublishedExport]
    public let problem: ExportJobProblem?
    public let cleanupErrors: [String]
    /// Local encoded outputs retained after a destination failure, not published delivery receipts.
    public let retainedDirectory: URL?
    public let canRetryPublication: Bool
    public var succeeded: Bool { problem == nil && cleanupErrors.isEmpty }
}

/// One instance per document. Render output is provisional until the renderer's final currency check.
/// The callback must use the production renderer, independent effect instances and admitted sources.
public actor ExportJob {
    public typealias Sink = @Sendable (_ firstFrame: Int64, _ stereo: [[Float]]) async throws -> Void
    public typealias Renderer = @Sendable (_ sink: @escaping Sink) async throws -> Void
    public typealias Currency = @Sendable () async throws -> Bool
    public typealias Progress = @Sendable (ExportJobProgress) async -> Void

    public private(set) var progress = ExportJobProgress(phase: .idle, completedFrames: 0, totalFrames: 0)
    private var running = false
    private var canceled = false
    private var deliveryFrames: Int64 = 0
    private var activeEncoder: ExportEncoder?
    private var activeMove: ExportMove?
    private let remuxFactory: ExportRemuxOperation.Factory
    private let temporaryDirectory: URL
    private let strategy: ExportJobStorage.Strategy
    private var lastNotification: ContinuousClock.Instant?

    private struct Pending {
        let delivery: ExportDelivery
        let file: VerifiedExport
        let report: ExportLoudnessReport
        let encoder: ExportEncoder
    }

    private struct Recovery {
        let staging: ExportEncoderStaging
        let request: ExportJobRequest
        var remaining: [Pending]
        var published: [PublishedExport]
        var cleanupErrors: [String] = []
        let isCurrent: Currency
        let validateSources: Currency?
    }
    private var recovery: Recovery?

    public init() {
        remuxFactory = ExportRemuxOperation.system
        strategy = .automatic
        temporaryDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    }
    init(temporaryDirectory: URL, strategy: ExportJobStorage.Strategy = .automatic,
         remuxFactory: @escaping ExportRemuxOperation.Factory = ExportRemuxOperation.system) {
        self.strategy = strategy
        self.remuxFactory = remuxFactory
        self.temporaryDirectory = temporaryDirectory
    }
    public func cancel() async {
        if running {
            canceled = true
            activeMove?.cancel()
            await activeEncoder?.requestCancellation()
        }
    }

    public func run(_ request: ExportJobRequest, isCurrent: @escaping Currency,
                    validateSources: Currency? = nil,
                    render: @escaping Renderer, progress notify: @escaping Progress = { _ in }) async throws -> ExportJobResult {
        guard !running else { throw ExportFailure.invalidState }
        recovery = nil
        running = true
        canceled = false
        defer { running = false; activeEncoder = nil }
        let scope = request.directory.startAccessingSecurityScopedResource()
        defer { if scope { request.directory.stopAccessingSecurityScopedResource() } }
        var storage: ExportJobStorage?
        var intermediate: ExportIntermediate?
        var encoders: [ExportEncoder] = []
        var pending: [Pending] = []
        var published: [PublishedExport] = []
        var problem: ExportJobProblem?
        var cleanupErrors: [String] = []
        var retainedDirectory: URL?
        do {
            await update(.preflight, total: request.productionFrames.count64, notify: notify)
            try await check(isCurrent, sources: validateSources)
            let owned = try ExportJobStorage(request: request, temporaryDirectory: temporaryDirectory, strategy: strategy)
            storage = owned
            let pcm = try ExportIntermediate(directory: owned.directory, frames: request.productionFrames)
            intermediate = pcm
            await update(.rendering, total: request.productionFrames.count64, notify: notify)
            try await render { [self] first, stereo in
                try await check(isCurrent)
                try await pcm.append(firstFrame: first, stereo: stereo)
                let count = await pcm.writtenFrames
                await advance(count, notify: notify)
            }
            try await pcm.finish()
            try await check(isCurrent, sources: validateSources)
            for (index, delivery) in request.deliveries.enumerated() {
                let expected = Int64((Double(request.productionFrames.count64)
                    * Double(delivery.settings.sampleRate) / 48_000).rounded())
                let targets = try delivery.normalization.targets(channels: delivery.settings.channels)
                var plan: ExportGainPlan?
                if let targets {
                    await update(.measuring(delivery: index), total: expected, notify: notify)
                    try await check(isCurrent, sources: validateSources)
                    let meter = ExportLoudnessAccumulator(settings: delivery.settings)
                    deliveryFrames = 0
                    try await pcm.convert(delivery: delivery, measuring: true) { [self] samples in
                        try await check(isCurrent)
                        try await meter.append(samples)
                        await deliveryProgress(Int64(samples.count / delivery.settings.channels), notify: notify)
                    }
                    guard deliveryFrames == expected else { throw ExportFailure.verification("Incomplete loudness pass") }
                    plan = ExportGainPlan(target: targets.loudness, ceiling: targets.ceiling, measured: await meter.finish())
                }
                var gainDB = plan?.initialGain ?? 0
                var correctionPasses = 0
                var peakConstrained = false
                var prior: (file: VerifiedExport, encoder: ExportEncoder, gain: Double, error: Double)?
                while true {
                    deliveryFrames = 0
                    if correctionPasses == 0 {
                        await update(.converting(delivery: index), total: expected, notify: notify)
                    } else {
                        await update(.correcting(delivery: index, attempt: correctionPasses), total: expected, notify: notify)
                    }
                    try await check(isCurrent, sources: validateSources)
                    try owned.validateOwnership()
                    let encoder = try ExportEncoder(stagingDirectory: owned.directory,
                        settings: delivery.settings, metadata: delivery.metadata, remuxFactory: remuxFactory)
                    encoders.append(encoder)
                    activeEncoder = encoder
                    try await pcm.convert(delivery: delivery, gainDB: gainDB) { [self] samples in
                        try await check(isCurrent)
                        try await encoder.append(interleaved: samples)
                        await deliveryProgress(Int64(samples.count / delivery.settings.channels), notify: notify)
                    }
                    await update(.verifying(delivery: index), total: expected, notify: notify)
                    try await check(isCurrent, sources: validateSources)
                    let file = try await encoder.finish(progress: { [self] decoded in
                        await advance(min(decoded, expected - 1), notify: notify)
                    }, check: { [self] in try await check(isCurrent) })
                    activeEncoder = nil
                    await advance(expected, notify: notify)
                    try await check(isCurrent, sources: validateSources)
                    var selected = file
                    var owner = encoder
                    if let plan, let prior {
                        // A level correction is optional. Keep the safe original
                        // if the new encode clips, gates out or moves farther away.
                        try owned.validateOwnership()
                        if let peak = file.loudness.truePeakDBTP, peak <= plan.peakLimit,
                           let actual = file.loudness.integratedLUFS, abs(plan.target - actual) < prior.error {
                            try await prior.encoder.cancel()
                        } else {
                            peakConstrained = peakConstrained || (file.loudness.truePeakDBTP.map { $0 > plan.peakLimit } == true)
                            try await encoder.cancel()
                            try await prior.encoder.validateFinishedOutput()
                            selected = prior.file
                            owner = prior.encoder
                            gainDB = prior.gain
                        }
                    } else if let plan, let peak = file.loudness.truePeakDBTP, peak > plan.peakLimit {
                        guard correctionPasses < 3 else {
                            throw ExportFailure.verification("Decoded true peak cannot satisfy the ceiling and reconstruction safety reserve after three corrective re-encodes")
                        }
                        gainDB -= peak - plan.peakLimit + 0.1
                        peakConstrained = true
                        correctionPasses += 1
                        try owned.validateOwnership()
                        try await encoder.cancel()
                        continue
                    } else if let plan, correctionPasses == 0, let actual = file.loudness.integratedLUFS,
                              let adjusted = plan.correction(for: file.loudness, gain: gainDB) {
                        prior = (file, encoder, gainDB, abs(plan.target - actual))
                        gainDB = adjusted
                        correctionPasses += 1
                        continue
                    }
                    let status = plan?.status(for: selected.loudness, gain: gainDB, peakConstrained: peakConstrained) ?? .off
                    let report = ExportLoudnessReport(measurement: selected.loudness,
                        requestedTargetLUFS: targets?.loudness, ceilingDBTP: targets?.ceiling,
                        appliedGainDB: gainDB, correctionGainDB: gainDB - (plan?.initialGain ?? 0),
                        correctionPasses: correctionPasses, targetStatus: status)
                    pending.append(.init(delivery: delivery, file: selected, report: report, encoder: owner))
                    break
                }
            }
            await update(.publishing, total: pending.reduce(0) { $0 + $1.file.inputFrames }, notify: notify)
            try await pcm.validate()
            while let item = pending.first {
                let receipt = try await publish(item, storage: owned, current: isCurrent,
                                                sources: validateSources, notify: notify)
                published.append(receipt)
                pending.removeFirst()
            }
        } catch {
            let kind: ExportJobProblem.Kind
            if canceled || Task.isCancelled || error is CancellationError { kind = .canceled }
            else if let value = error as? ExportJobProblem { kind = value.kind }
            else {
                switch progress.phase {
                case .preflight, .publishing: kind = .destination
                case .rendering: kind = .rendering
                default: kind = .encoding
                }
            }
            let message = (error as? ExportJobProblem)?.message ?? String(describing: error)
            problem = .init(kind: kind, message: message)
            if kind == .destination, progress.phase == .publishing, let storage, !pending.isEmpty {
                do {
                    try storage.validateOwnership()
                    for item in pending { try await item.encoder.validateFinishedOutput() }
                    try storage.validateOwnership()
                    retainedDirectory = storage.directory
                    recovery = Recovery(staging: storage.staging, request: request, remaining: pending,
                                        published: published, isCurrent: isCurrent, validateSources: validateSources)
                    problem = .init(kind: kind, message: "\(message)\nUnpublished files were retained at \(storage.directory.path). Reverify them before use.")
                } catch { cleanupErrors.append(String(describing: error)) }
            }
        }
        await update(.cleaning, total: request.productionFrames.count64, notify: notify)
        var mayClean = true
        do { try storage?.validateOwnership() }
        catch { mayClean = false; cleanupErrors.append(String(describing: error)) }
        do { if mayClean { try await intermediate?.cleanup() } }
        catch { cleanupErrors.append(String(describing: error)) }
        do { try await intermediate?.close() }
        catch { cleanupErrors.append(String(describing: error)) }
        do { try storage?.cleanupPublication() }
        catch { cleanupErrors.append(String(describing: error)) }
        for encoder in encoders where mayClean && !(recovery?.remaining.contains { $0.encoder === encoder } ?? false) {
            do { try await encoder.cancel() }
            catch { cleanupErrors.append(String(describing: error)) }
        }
        do { if mayClean && retainedDirectory == nil { try storage?.cleanup() } }
        catch { cleanupErrors.append(String(describing: error)) }
        recovery?.cleanupErrors = cleanupErrors
        if problem == nil, !cleanupErrors.isEmpty {
            problem = .init(kind: .cleanup, message: "Export files were published, but private staging cleanup failed")
        }
        await update(problem == nil ? .completed : problem?.kind == .canceled ? .canceled : .failed,
                     total: request.productionFrames.count64, notify: notify)
        return .init(published: published, problem: problem, cleanupErrors: cleanupErrors,
                     retainedDirectory: retainedDirectory, canRetryPublication: recovery != nil)
    }

    private func publish(_ item: Pending, storage: ExportJobStorage, current: @escaping Currency,
                         sources: Currency?, notify: @escaping Progress) async throws -> PublishedExport {
        let file = item.file
        let start = progress.completedFrames
        let end = start + file.inputFrames
        try await check(current, sources: sources)
        let move = ExportMove()
        activeMove = move
        defer { activeMove = nil }
        let url = try await storage.publish(file, filename: item.delivery.filename, move: move,
            check: { [self] in try await check(current) },
            beforeCommit: { [self] in try await check(current, sources: sources) },
            progress: { [self] count in
                let fraction = Double(count) / (2 * Double(file.byteCount))
                await advance(min(start + Int64(fraction * Double(file.inputFrames)), end - 1), notify: notify)
            })
        await advance(end, notify: notify)
        return .init(url: url, settings: file.settings, inputFrames: file.inputFrames,
                     decodedFrames: file.decodedFrames, byteCount: file.byteCount, loudness: item.report)
    }

    /// A live job can retry only its own unpublished artifacts, under the original currency checks.
    public func retryPublication(to directory: URL, protectedLocations: [URL] = [],
                                 progress notify: @escaping Progress = { _ in }) async throws -> ExportJobResult {
        guard !running, var pending = recovery else { throw ExportFailure.invalidState }
        running = true
        canceled = false
        recovery = nil
        defer { running = false }
        let scope = directory.startAccessingSecurityScopedResource()
        defer { if scope { directory.stopAccessingSecurityScopedResource() } }
        var storage: ExportJobStorage?
        var problem: ExportJobProblem?
        var errors = pending.cleanupErrors
        let items = pending.remaining
        do {
            await update(.preflight, total: 0, notify: notify)
            try await check(pending.isCurrent, sources: pending.validateSources)
            let request = try ExportJobRequest(userSelectedDirectory: directory,
                protectedLocations: pending.request.protectedLocations + protectedLocations,
                productionFrames: pending.request.productionFrames, deliveries: items.map(\.delivery))
            let owned = try ExportJobStorage(request: request, temporaryDirectory: temporaryDirectory,
                                             strategy: strategy, retained: pending.staging)
            storage = owned
            for item in items { try await item.encoder.validateFinishedOutput() }
            try owned.validateOwnership()
            await update(.publishing, total: items.reduce(0) { $0 + $1.file.inputFrames }, notify: notify)
            while let item = pending.remaining.first {
                let receipt = try await publish(item, storage: owned, current: pending.isCurrent,
                                                sources: pending.validateSources, notify: notify)
                pending.published.append(receipt)
                pending.remaining.removeFirst()
            }
        } catch {
            let kind: ExportJobProblem.Kind = canceled || Task.isCancelled || error is CancellationError
                ? .canceled : (error as? ExportJobProblem)?.kind ?? .destination
            let message = (error as? ExportJobProblem)?.message ?? String(describing: error)
            problem = .init(kind: kind, message: "\(message)\nLocal files remain at \(pending.staging.directory.path).")
            if kind != .stale {
                do {
                    try pending.staging.validateDirectory()
                    for item in pending.remaining { try await item.encoder.validateFinishedOutput() }
                    recovery = pending
                } catch { errors.append(String(describing: error)) }
            }
        }
        await update(.cleaning, total: 0, notify: notify)
        do { try storage?.cleanupPublication() } catch { errors.append(String(describing: error)) }
        do {
            try pending.staging.validateDirectory()
            for item in items.prefix(items.count - pending.remaining.count) {
                do { try await item.encoder.cancel() } catch { errors.append(String(describing: error)) }
            }
            if pending.remaining.isEmpty { try pending.staging.cleanup() }
        } catch { errors.append(String(describing: error)) }
        recovery?.cleanupErrors = Array(Set(errors)).sorted()
        if problem == nil, !errors.isEmpty {
            problem = .init(kind: .cleanup, message: "Export files were published, but private staging cleanup failed")
        }
        await update(problem == nil ? .completed : problem?.kind == .canceled ? .canceled : .failed,
                     total: pending.request.productionFrames.count64, notify: notify)
        return .init(published: pending.published, problem: problem, cleanupErrors: errors,
                     retainedDirectory: pending.remaining.isEmpty ? nil : pending.staging.directory,
                     canRetryPublication: recovery != nil)
    }

    private func check(_ currency: Currency, sources: Currency? = nil) async throws {
        try Task.checkCancellation()
        guard !canceled else { throw CancellationError() }
        let current = try await currency()
        try Task.checkCancellation()
        guard !canceled else { throw CancellationError() }
        guard current else {
            throw ExportJobProblem(kind: .stale, message: "The document or source admission changed. Restart export.")
        }
        if let sources {
            guard try await sources() else {
                throw ExportJobProblem(kind: .stale, message: "The document or source admission changed. Restart export.")
            }
            try await check(currency)
        }
    }

    private func deliveryProgress(_ frames: Int64, notify: Progress) async {
        deliveryFrames += frames
        await advance(deliveryFrames, notify: notify)
    }

    private func advance(_ value: Int64, notify: Progress) async {
        guard value > progress.completedFrames else { return }
        let first = progress.completedFrames == 0
        progress = .init(phase: progress.phase, completedFrames: value, totalFrames: progress.totalFrames)
        let now = ContinuousClock.now
        if !first, value < progress.totalFrames, let lastNotification,
           lastNotification.duration(to: now) < .milliseconds(100) { return }
        lastNotification = now
        await notify(progress)
    }

    private func update(_ phase: ExportJobPhase, total: Int64, notify: Progress) async {
        progress = .init(phase: phase, completedFrames: phase == .completed ? total : 0, totalFrames: total)
        await notify(progress)
    }
}

extension Range<Int64> {
    var count64: Int64 { upperBound - lowerBound }
}
