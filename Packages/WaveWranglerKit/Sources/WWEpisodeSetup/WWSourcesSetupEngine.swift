import Foundation
import Observation
import UniformTypeIdentifiers
import WWCore
import WWSources

/// Maps WWSources' device-local observations onto Design's five-dimension presentation (states §3).
/// WWSources' diagnostic text is never shown; wording comes from `SourceStatus.swift`.
public enum WWSourcesStatusMapping {
    public static func audioAdmissionIssue(_ observation: AvailabilityObservation) -> String? {
        if observation.access == .staleBookmark {
            return "The saved permission is stale and could not be refreshed safely. Relink the original in Setup."
        }
        return snapshot(observation).audioAdmissionIssue
    }

    public static func snapshot(_ observation: AvailabilityObservation?) -> SourceStatusSnapshot {
        guard let observation else { return .checking }
        let checked = Dictionary(uniqueKeysWithValues: SourceDimension.allCases.map { ($0, observation.observedAt) })
        return SourceStatusSnapshot(
            location: location(observation),
            access: access(observation),
            residency: residency(observation.residency),
            transfer: transfer(observation.transfer),
            identity: identity(observation.identity),
            checkedAt: checked
        )
    }

    static func location(_ observation: AvailabilityObservation) -> LocationStatus {
        switch observation.location {
        case .present: return .known
        case let .moved(hint): return .moved(newFolder: folderName(ofPath: hint))
        case let .missing(occupied): return .missing(sameNamedFileAtOriginalLocation: occupied.value == true)
        case .unknown:
            if observation.locationEvidence == .noAccessRecord { return .unknown(reason: "this Mac has no saved location for it") }
            if observation.access == .denied { return .unknown(reason: "access was denied, so WaveWrangler couldn't check") }
            return .unknown(reason: "WaveWrangler couldn't check where it is")
        }
    }

    static func access(_ observation: AvailabilityObservation) -> AccessStatus {
        // A file that isn't at its location has nothing to grant: an unusable grant or unobserved access
        // is a consequence of the missing file, not a permission problem (denied ≠ missing). Relink is
        // the remedy, offered by Location.
        if case .missing = observation.location, observation.access != .denied, observation.access != .granted {
            return .notChecked(reason: "the file wasn't found")
        }
        return switch observation.access {
        case .granted: .granted
        // A stale bookmark still reported after evaluation could not be refreshed automatically.
        case .staleBookmark, .needsRegrant: .needsPermission
        case .denied: .denied
        case .unknown:
            observation.accessEvidence == .noAccessRecord
                ? .unknown(reason: "this Mac has no saved permission for it")
                : .unknown(reason: "macOS didn't report it")
        }
    }

    static func residency(_ state: ResidencyState) -> ResidencyStatus {
        switch state {
        case .local: .local
        case .cloudPlaceholder, .downloading: .cloudOnly
        case .unknown: .unknown
        }
    }

    static func transfer(_ state: TransferState) -> TransferStatus {
        switch state {
        case .unknown, .idle: .idle
        case .notRequested(.availabilityOff): .downloadsOff
        case .notRequested(.unsupportedLocation): .unsupportedLocation
        // Nothing was requested: access/location already show the remedy. Never "Waiting to download".
        case .notRequested(.awaitingAccess): .idle
        case .requested: .downloading(fraction: nil)
        case let .inProgress(fraction): .downloading(fraction: fraction.value)
        case .canceled: .canceled
        case let .failed(error): .failed(reason: describe(error))
        // The provider reported a network/iCloud-server error: an observed connection failure (T29/T30).
        case .offlineOrUnknown(.some): .noConnection
        // A stall without any reported error: connection loss is not observed, so say only that.
        case .offlineOrUnknown(.none): .failed(reason: "no progress was reported")
        }
    }

    static func identity(_ state: IdentityState) -> IdentityStatus {
        switch state {
        case .unknown, .unverified(.noRecordedEvidence), .unverified(.insufficientEvidence): .notChecked
        // Details equal the recorded baseline: exactly Design's "Details match" (audio not compared).
        case .matchesRecorded: .detailsMatch
        case .unverified(.baselineNotUserConfirmed): .confirmationNeeded
        case let .changed(fields): .changed(differences: differ(fields), acceptedByUser: false)
        case let .mismatch(fields): .mismatch(differences: differ(fields))
        }
    }

    public static func fieldName(_ field: FingerprintField) -> String {
        switch field {
        case .fileSize: "Size"
        case .creationDate: "Created"
        case .contentModificationDate: "Modified"
        case .fileIdentifier: "File ID"
        case .volumeUUID: "Volume"
        case .contentType: "Kind"
        }
    }

    static func differ(_ fields: [FingerprintField]) -> String {
        fields.isEmpty ? "details differ" : fields.map { fieldName($0).lowercased() }.joined(separator: ", ") + " differ"
    }

    static func describe(_ error: SourceErrorDescriptor) -> String {
        let text = NSError(domain: error.domain, code: error.code).localizedDescription
        return text.isEmpty ? "error \(error.code)" : text
    }

    static func folderName(ofPath path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return URL(filePath: path).deletingLastPathComponent().lastPathComponent
    }

    public static func details(_ fingerprint: FileSystemFingerprint?, path: String?) -> FileDetails {
        FileDetails(
            name: path.map { URL(filePath: $0).lastPathComponent },
            size: fingerprint?.fileSize.value,
            created: fingerprint?.creationDate.value,
            modified: fingerprint?.contentModificationDate.value,
            kind: fingerprint?.contentType.value.map { UTType($0)?.localizedDescription ?? $0 },
            folderName: folderName(ofPath: path)
        )
    }

    /// Relink sheet comparison from the engine's identity comparison (file-system metadata only).
    public static func comparison(recorded: DeviceAccessRecord?, proposal: RelinkProposal, chosenName: String, otherSourceName: (SourceID) -> String) -> RelinkComparison {
        let recordedFingerprint = recorded?.recordedIdentity?.fingerprint
        let recordedDetails = details(recordedFingerprint, path: recorded?.lastKnownPath)
        var chosenDetails = details(proposal.candidateFingerprint, path: nil)
        chosenDetails.name = chosenName
        let (differing, unknown): ([FingerprintField], [FingerprintField]) = switch proposal.comparison {
        case .matches: ([], [])
        case let .differs(fields, unknownFields): (fields, unknownFields)
        case let .unknown(fields): ([], fields)
        }
        func result(_ fields: [FingerprintField]) -> RelinkComparison.Result {
            if fields.contains(where: differing.contains) { return .different }
            if fields.contains(where: unknown.contains) { return .unknown }
            return .same
        }
        let format = FileDetailFormatter.standard
        let nameResult: RelinkComparison.Result = recordedDetails.name.map { $0 == chosenName ? .same : .different } ?? .unknown
        let rows: [RelinkComparison.Row] = [
            .init(field: "Name", recorded: recordedDetails.name ?? "Unknown", chosen: chosenName, result: nameResult),
            .init(field: "Size", recorded: recordedDetails.size.map(format.size) ?? "Unknown", chosen: chosenDetails.size.map(format.size) ?? "Unknown", result: result([.fileSize])),
            .init(field: "Created", recorded: recordedDetails.created.map(format.date) ?? "Unknown", chosen: chosenDetails.created.map(format.date) ?? "Unknown", result: result([.creationDate])),
            .init(field: "Modified", recorded: recordedDetails.modified.map(format.date) ?? "Unknown", chosen: chosenDetails.modified.map(format.date) ?? "Unknown", result: result([.contentModificationDate])),
            .init(field: "Kind", recorded: recordedDetails.kind ?? "Unknown", chosen: chosenDetails.kind ?? "Unknown", result: result([.contentType])),
            .init(field: "File ID", recorded: recordedFingerprint == nil ? "Unknown" : "Recorded", chosen: proposal.candidateFingerprint == nil ? "Unknown" : "Read", result: result([.fileIdentifier, .volumeUUID])),
        ]
        let outcome: RelinkComparison.Outcome
        switch proposal.availability {
        case .ready:
            if let other = proposal.alreadyLinkedTo {
                outcome = .alreadyLinked(otherSource: otherSourceName(other))
            } else {
                switch proposal.comparison {
                case .matches: outcome = .match
                case let .differs(fields, _): outcome = .different(fields: fields.map(fieldName))
                case let .unknown(fields):
                    outcome = .unknown(reason: recorded?.recordedIdentity == nil
                        ? "this Mac has no recorded file details for this source"
                        : "these details aren't available: \(fields.map { fieldName($0).lowercased() }.joined(separator: ", "))")
                }
            }
        case .notAFile: outcome = .unavailable(reason: "it isn't a file")
        case .permissionDenied: outcome = .unavailable(reason: "macOS or the file's owner denied access")
        case .notFound: outcome = .unavailable(reason: "it wasn't found")
        case .bookmarkFailed, .metadataUnavailable: outcome = .unavailable(reason: "macOS couldn't save permission to reach it")
        }
        return RelinkComparison(rows: rows, outcome: outcome)
    }
}

/// Authority is scoped to one live engine/scan/candidate. No public initializer or serialized form.
public struct PendingSourceImport: Hashable, Sendable {
    fileprivate let id: UUID
    fileprivate let owner: UUID
    fileprivate let scan: UUID
    fileprivate let candidate: UUID
    public let source: SourceID
}

/// Frozen read evidence, usable only while `validatePendingImport` still admits its token.
public struct PendingSourceImportRead: Sendable {
    public let source: SourceRecord
    public let location: URL
    public let witness: RawSourceIdentity
}

/// `SourceSetupEngine` backed by WWSources for one show: device-local records keyed by
/// `DeviceAccessKey(showID, sourceID)`, the metadata-only importer, availability monitor, transfer
/// controller and relink evaluator. Only explicit import/legacy/relink approval captures a guarded
/// read-only witness. Referenced files are never written.
@MainActor
public final class WWSourcesSetupEngine: SourceSetupEngine {
    public nonisolated let pauseSupported = false
    public let showID: ShowID
    public let store: any DeviceAccessStore
    public let context: SourceAccessContext
    public let monitor: SourceAvailabilityMonitor
    private let preference: (any SourceDownloadPreference)?
    /// Import plans keyed by scan token, so concurrent scans in different windows never mix.
    var plans: [UUID: ImportPlan] = [:]
    var audioScans: [UUID: AudioImportSession] = [:]
    var pendingAudio: [UUID: PendingAudioState] = [:]
    var preparingAudio: Set<UUID> = []
    private let pendingOwner = UUID()
    private struct PendingImport {
        let token: PendingSourceImport
        var record: DeviceAccessRecord?
        var witness: RawSourceIdentity?
    }
    private var pendingImports: [UUID: PendingImport] = [:]
    private var isShutDown = false
    private var proposals: [SourceID: (url: URL, proposal: RelinkProposal, previous: DeviceAccessRecord?)] = [:]
    private struct RelinkRestoration {
        var previous: DeviceAccessRecord?
        var applied: DeviceAccessSnapshot
    }
    private var previousRecords: [UUID: RelinkRestoration] = [:]
    let captureRawIdentity: (@Sendable (URL, FileSystemFingerprint) async throws -> RawSourceIdentity)?
    private var defaultsObserver: NSObjectProtocol?
    /// Engine-owned work that touches the monitor; shutdown cancels and awaits it before stopping.
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Open `observe` streams and the signal each one is waiting on.
    private var observers: [UUID: (continuation: AsyncStream<[SourceID: SourceStatusSnapshot]>.Continuation, signal: WakeSignal?)] = [:]
    /// Display names of sources in this show, for "already used for …" (set by the UI).
    public var sourceNames: (SourceID) -> String = { _ in "another source" }
    /// Sources still present in the show. Nil keeps the conservative device-record-only behavior.
    public var activeSourceIDs: (() -> Set<SourceID>?)?

    /// `connectivity`: when given, each network reconnect retries "No connection" downloads while
    /// downloads are on (T30); nil never retries automatically.
    public init(showID: ShowID, store: any DeviceAccessStore, context: SourceAccessContext = SourceAccessContext(), preference: (any SourceDownloadPreference)? = nil, transferPolicy: TransferPolicy = TransferPolicy(), connectivity: (any ConnectivitySignal)? = nil, captureRawIdentity: (@Sendable (URL, FileSystemFingerprint) async throws -> RawSourceIdentity)? = nil) {
        self.showID = showID
        self.store = store
        self.context = context
        self.preference = preference
        self.captureRawIdentity = captureRawIdentity
        let setting = SourceAvailabilitySetting(downloadSourcesAutomatically: preference?.downloadsAutomatically)
        monitor = SourceAvailabilityMonitor(showID: showID, store: store, context: context, setting: setting, transferPolicy: transferPolicy)
        monitor.start()
        if preference != nil {
            // Settings writes "Download sources automatically" to UserDefaults; follow it live.
            defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncSetting() }
            }
        }
        if let connectivity {
            let reconnects = connectivity.reconnects()
            spawn { [weak self, monitor] in
                for await _ in reconnects {
                    guard let self, self.isRunning else { return }
                    // Apply the current preference first (awaited), so OFF can never be overtaken by a retry.
                    if let preference = self.preference {
                        await monitor.setAvailabilitySetting(SourceAvailabilitySetting(downloadSourcesAutomatically: preference.downloadsAutomatically))
                    }
                    await monitor.connectivityRestored()
                }
            }
        }
    }

    isolated deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        let monitor = monitor
        Task { await monitor.stop() }
    }

    /// Show closed: finishes every open observation stream, cancels and awaits in-flight engine work,
    /// then stops the monitor (no transfer can start afterwards) and stops following the download
    /// preference. Idempotent.
    public func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = nil
        plans.removeAll()
        pendingImports.removeAll()
        audioScans.removeAll()
        pendingAudio.removeAll()
        preparingAudio.removeAll()
        for observer in observers.values {
            observer.continuation.finish()
            observer.signal?.fire()
        }
        observers.removeAll()
        let pending = Array(tasks.values)
        tasks.removeAll()
        for task in pending { task.cancel() }
        for task in pending { await task.value }
        await monitor.stop()
    }

    /// Runs monitor work as tracked engine work; returns nil (doing nothing) after shutdown.
    private func tracked<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T? {
        guard !isShutDown else { return nil }
        let id = UUID()
        let task = Task { @MainActor in await work() }
        tasks[id] = Task { _ = await task.value }
        defer { tasks[id] = nil }
        return await task.value
    }

    /// Fire-and-forget tracked monitor work.
    private func spawn(_ work: @escaping @MainActor () async -> Void) {
        guard !isShutDown else { return }
        let id = UUID()
        tasks[id] = Task { @MainActor [weak self] in
            await work()
            self?.tasks[id] = nil
        }
    }

    public var isRunning: Bool { !isShutDown }

    /// Applies the current "Download sources automatically" preference to the engine.
    public func syncSetting() {
        guard !isShutDown, let preference else { return }
        let setting = SourceAvailabilitySetting(downloadSourcesAutomatically: preference.downloadsAutomatically)
        guard setting != monitor.setting else { return }
        spawn { [monitor] in await monitor.setAvailabilitySetting(setting) }
    }

    private func key(_ sourceID: SourceID) -> DeviceAccessKey { DeviceAccessKey(showID: showID, sourceID: sourceID) }

    private func activeRecords(_ records: [DeviceAccessRecord]) -> [DeviceAccessRecord] {
        guard let active = activeSourceIDs?() else { return records }
        return records.filter { active.contains($0.sourceID) }
    }

    public func scanForImport(_ urls: [URL], episodeSourceIDs: [SourceID]) async throws(SourceEngineError) -> ImportScan {
        guard !isShutDown else { throw .unavailable(reason: "the show was closed") }
        let existing = activeRecords((try? await store.records(in: showID)) ?? [])
        let importer = SourceImporter(context: context)
        let showID = showID
        let plan: ImportPlan
        do {
            plan = try await Task.detached { try await importer.plan(selection: urls, showID: showID, existingRecords: existing) }.value
        } catch {
            throw .failed(reason: error.localizedDescription)
        }
        guard !isShutDown, !Task.isCancelled else {
            throw .failed(reason: "the import was canceled or the show was closed")
        }
        let token = UUID()
        plans[token] = plan
        let inEpisode = Set(episodeSourceIDs)
        var suggestions: [UUID: CandidateSuggestions] = [:]
        for group in plan.suggestions.recorderGroups {
            let reason = group.basis.contains(.folderStructure)
                ? "Suggested because the files share folder \(group.name)"
                : "Suggested because the file names follow the same pattern"
            for id in group.sourceIDs { suggestions[id.rawValue, default: CandidateSuggestions()].group = Suggestion(value: group.name, reason: reason) }
        }
        for speaker in plan.suggestions.speakers {
            for id in speaker.sourceIDs {
                suggestions[id.rawValue, default: CandidateSuggestions()].speaker = Suggestion(value: speaker.name, reason: "Suggested because the file name contains “\(speaker.name)”")
            }
        }
        let candidates = plan.items.map { item in
            ImportCandidate(
                id: item.sourceRecord.id.rawValue,
                details: WWSourcesStatusMapping.details(item.accessRecord.recordedIdentity?.fingerprint, path: item.accessRecord.lastKnownPath),
                kind: .recording(typeFromNameOnly: true),
                alreadyInEpisode: item.possibleDuplicates.contains(where: inEpisode.contains),
                residency: .unknown
            )
        }
        let skipped = plan.skipped.byCategory
        let notRecordings = [ImportItemCategory.projectOrSession, .transcriptOrDocument, .otherFile, .symbolicLink].reduce(0) { $0 + (skipped[$1] ?? 0) }
        let counts = ImportScan.SkipCounts(
            notRecordings: notRecordings,
            hidden: skipped[.hidden] ?? 0,
            unreadable: plan.skipped.unreadableEntries + plan.failures.count,
            duplicates: plan.skipped.duplicateSelections
        )
        let chosen = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
        return ImportScan(
            token: token,
            candidates: candidates,
            chosenDisplayName: chosen,
            folderCount: skipped[.directory] ?? 0,
            fileCount: candidates.count + notRecordings + counts.hidden,
            uncountedSkips: counts,
            suggestions: suggestions
        )
    }

    public func commitImport(_ accepted: [UUID: SourceID], fromScan token: UUID) async throws(SourceEngineError) {
        guard let plan = plans.removeValue(forKey: token) else {
            throw .failed(reason: "the file list is out of date; choose the files again")
        }
        let byID = Dictionary(plan.items.map { ($0.sourceRecord.id.rawValue, $0.accessRecord) }, uniquingKeysWith: { first, _ in first })
        var records: [DeviceAccessRecord] = []
        for (candidateID, sourceID) in accepted {
            guard let record = byID[candidateID], record.sourceID == sourceID else {
                throw .failed(reason: "WaveWrangler has no permission record for one of the chosen files")
            }
            records.append(record)
        }
        // Scanning stays metadata-only. The Import button is the explicit authorization boundary.
        if context.io is SystemSourceIO || captureRawIdentity != nil {
            guard let captureRawIdentity else {
                throw .failed(reason: "source authorization is unavailable; no recordings were authorized")
            }
            do {
                let evaluator = RelinkEvaluator(context: context)
                let others = activeRecords(try await store.records(in: showID)) + records
                var confirmed: [DeviceAccessRecord] = []
                for record in records {
                    guard let bookmark = record.bookmark,
                          case let .resolved(url, stale) = context.io.resolveBookmark(bookmark), !stale
                    else { throw SourceEngineError.failed(reason: "choose the original recordings again") }
                    let proposal = evaluator.evaluate(candidate: url, for: record.key, record: record, otherRecords: others)
                    guard proposal.comparison.isExactMatch, proposal.alreadyLinkedTo == nil else {
                        throw SourceEngineError.failed(reason: "a chosen recording changed or is already linked; choose the recordings again")
                    }
                    confirmed.append(try await evaluator.applyConfirmed(
                        proposal, to: record, captureRawIdentity: captureRawIdentity
                    ))
                }
                let latest = activeRecords(try await store.records(in: showID))
                for record in confirmed {
                    guard !isShutDown, activeSourceIDs?()?.contains(record.sourceID) != false,
                          try await store.record(for: record.key) == nil,
                          let path = record.lastKnownPath else {
                        throw SourceEngineError.failed(reason: "the show or source record changed during import; try again")
                    }
                    let proposal = evaluator.evaluate(
                        candidate: URL(filePath: path), for: record.key, record: record,
                        otherRecords: latest + confirmed
                    )
                    guard proposal.canApply, proposal.comparison.isExactMatch, proposal.alreadyLinkedTo == nil else {
                        throw SourceEngineError.failed(reason: "a chosen recording changed or is already linked; choose the recordings again")
                    }
                }
                records = confirmed
            } catch let error as SourceEngineError {
                throw error
            } catch {
                throw .failed(reason: "recordings weren't authorized: \(error.localizedDescription)")
            }
        }
        let outcome: Result<Void, any Error>? = await tracked { [monitor] in
            do {
                try await monitor.adopt(records)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        switch outcome {
        case nil: throw .failed(reason: "the show was closed")
        case let .failure(error)?: throw .failed(reason: error.localizedDescription)
        case .success?: break
        }
    }

    public func discardScan(_ token: UUID) async {
        plans[token] = nil
        pendingImports = pendingImports.filter { $0.value.token.scan != token }
        audioScans[token] = nil
        pendingAudio = pendingAudio.filter { $0.value.token.scan != token }
    }

    /// Called only by an explicit Import action, never by scan/review. Canonical and device-local
    /// stores remain untouched while the caller qualifies the audio through the normal decoder.
    public func preparePendingImport(
        candidate: UUID, fromScan scan: UUID
    ) async throws -> PendingSourceImport {
        try Task.checkCancellation()
        guard !isShutDown, let plan = plans[scan],
              let item = plan.items.first(where: { $0.sourceRecord.id.rawValue == candidate }),
              item.possibleDuplicateOf == nil,
              !pendingImports.values.contains(where: { $0.token.candidate == candidate }),
              let captureRawIdentity else {
            throw SourceEngineError.failed(reason: "The chosen audio is already referenced, out of date, or cannot be authorized. Choose it again.")
        }
        let token = PendingSourceImport(id: UUID(), owner: pendingOwner, scan: scan,
                                        candidate: candidate, source: item.sourceRecord.id)
        pendingImports[token.id] = PendingImport(token: token)
        do {
            let record = item.accessRecord
            let others = activeRecords(try await store.records(in: showID))
                + pendingImports.values.compactMap(\.record)
            try requirePending(token)
            guard let bookmark = record.bookmark,
                  case let .resolved(url, stale) = context.io.resolveBookmark(bookmark), !stale else {
                throw SourceEngineError.failed(reason: "The audio permission changed. Choose the file again.")
            }
            guard case let .success(metadata) = context.withScopedAccess(to: url, { context.io.metadata(at: $0) }),
                  metadata.residency.0 == .local, metadata.isDataless.value == false,
                  metadata.volumeIsLocal.value == true else {
                throw SourceEngineError.unavailable(reason: "Add Audio requires a fully local, accessible original. No cloud download or materialization was requested. Make the file available explicitly, then choose it again.")
            }
            let evaluator = RelinkEvaluator(context: context)
            let proposal = evaluator.evaluate(candidate: url, for: record.key, record: record, otherRecords: others)
            if let linked = proposal.alreadyLinkedTo {
                let path = others.first(where: { $0.sourceID == linked })?.lastKnownPath
                let name = path.map { URL(filePath: $0).lastPathComponent } ?? item.sourceRecord.displayNameHint
                throw SourceEngineError.failed(reason: "This show already references “\(name)”. Open the episode containing that source, then choose the file again to review reuse. Recording sources cannot be reused as Audio Clips.")
            }
            switch proposal.comparison {
            case .matches:
                break
            case let .differs(fields, _):
                let details = fields.map(WWSourcesStatusMapping.fieldName).joined(separator: ", ")
                throw SourceEngineError.failed(reason: "The selected file's details changed after review (\(details)). Review the original again.")
            case let .unknown(fields):
                let details = fields.map(WWSourcesStatusMapping.fieldName).joined(separator: ", ")
                throw SourceEngineError.failed(reason: "WaveWrangler could not verify the selected file's details (\(details)). Confirm the original is kept on this Mac, then choose it again.")
            }
            let confirmed = try await evaluator.applyConfirmed(
                proposal, to: record, captureRawIdentity: captureRawIdentity)
            try requirePending(token)
            // Adapters around SystemSourceIO may not retain the raw field; the live capture is still
            // required and verified, rather than treating a metadata-only test adapter as permission.
            guard let fingerprint = proposal.candidateFingerprint else {
                throw SourceEngineError.failed(reason: "The chosen audio has no verifiable file identity.")
            }
            let witness: RawSourceIdentity
            if let raw = confirmed.recordedIdentity?.rawWitness { witness = raw }
            else { witness = try await captureRawIdentity(url, fingerprint) }
            try requirePending(token)
            pendingImports[token.id]?.record = confirmed
            pendingImports[token.id]?.witness = witness
            _ = try await validatePendingImport(token)
            return token
        } catch {
            pendingImports[token.id] = nil
            throw error
        }
    }

    public func validatePendingImport(_ token: PendingSourceImport) async throws -> PendingSourceImportRead {
        try requirePending(token)
        guard let pending = pendingImports[token.id], let record = pending.record,
              let witness = pending.witness, witness.isUsable,
              let fingerprint = record.recordedIdentity?.fingerprint, let bookmark = record.bookmark,
              case let .resolved(url, stale) = context.io.resolveBookmark(bookmark), !stale,
              let captureRawIdentity else {
            throw SourceEngineError.failed(reason: "The pending audio authorization is unavailable.")
        }
        let records = try await store.records(in: showID)
        try requirePending(token)
        guard !records.contains(where: { $0.key == record.key }) else {
            throw SourceEngineError.failed(reason: "An access record changed during import. Relink the audio instead.")
        }
        let proposal = RelinkEvaluator(context: context).evaluate(
            candidate: url, for: record.key, record: record,
            otherRecords: activeRecords(records) + pendingImports.values.compactMap(\.record))
        guard proposal.canApply, proposal.comparison.isExactMatch, proposal.alreadyLinkedTo == nil,
              try await captureRawIdentity(url, fingerprint) == witness else {
            throw SourceEngineError.failed(reason: "The original audio or its permission changed during import.")
        }
        try requirePending(token)
        guard let item = plans[token.scan]?.items.first(where: { $0.sourceRecord.id == token.source }) else {
            throw SourceEngineError.failed(reason: "The pending file list is no longer available.")
        }
        return PendingSourceImportRead(source: item.sourceRecord, location: url, witness: witness)
    }

    public func discardPendingImport(_ token: PendingSourceImport) {
        guard token.owner == pendingOwner else { return }
        pendingImports[token.id] = nil
    }

    /// Consumes the entire batch once, only after the caller's single canonical edit. The caller
    /// checks its exact publication/controller identity after every suspension. No unconditional
    /// save or canonical rollback is permitted on this path.
    public func adoptPendingImports(
        _ tokens: [PendingSourceImport],
        validatingPublication: @MainActor () throws -> Void
    ) async throws {
        guard !tokens.isEmpty, Set(tokens).count == tokens.count else {
            throw SourceEngineError.failed(reason: "The pending audio batch is empty or contains duplicate tokens.")
        }
        var records: [DeviceAccessRecord] = []
        var reads: [PendingSourceImportRead] = []
        for token in tokens {
            try validatingPublication()
            reads.append(try await validatePendingImport(token))
            try validatingPublication()
            guard activeSourceIDs?()?.contains(token.source) != false,
                  let record = pendingImports[token.id]?.record else {
                throw SourceEngineError.failed(reason: "The published audio source is no longer owned by this import.")
            }
            records.append(record)
        }
        try validatingPublication()
        for token in tokens { pendingImports[token.id] = nil }
        try await adoptAudioRecords(records, reads: reads, validatingPublication: validatingPublication)
    }

    func consumePendingImport(_ token: PendingSourceImport) throws -> DeviceAccessRecord {
        try requirePending(token)
        guard let record = pendingImports.removeValue(forKey: token.id)?.record else {
            throw SourceEngineError.failed(reason: "The pending audio access was already consumed.")
        }
        return record
    }

    func adoptAudioRecords(
        _ records: [DeviceAccessRecord], reads: [PendingSourceImportRead],
        validatingPublication: @MainActor () throws -> Void,
        validatingOrigins: @MainActor () async throws -> Void = {}
    ) async throws {
        guard let importStore = store as? any DeviceAccessImportStore else {
            throw SourceEngineError.unavailable(reason: "This access store cannot safely adopt staged audio. Relink the blocked references.")
        }
        guard !records.isEmpty, records.count == reads.count else {
            throw SourceEngineError.failed(reason: "The pending audio access batch is empty or incomplete.")
        }
        try validatingPublication()
        try await validatingOrigins()
        try validatingPublication()
        let inserted = try await importStore.insertNew(records)
        do {
            try Task.checkCancellation()
            try validatingPublication()
            guard !isShutDown, let captureRawIdentity else {
                throw SourceEngineError.failed(reason: "The show closed before audio access was adopted.")
            }
            for (record, read) in zip(records, reads) {
                guard activeSourceIDs?()?.contains(read.source.id) != false,
                      let fingerprint = record.recordedIdentity?.fingerprint,
                      try await captureRawIdentity(read.location, fingerprint) == read.witness else {
                    throw SourceEngineError.failed(reason: "The original audio changed while adopting access.")
                }
                try Task.checkCancellation()
                try validatingPublication()
            }
            for snapshot in inserted {
                guard let current = try await importStore.snapshot(for: snapshot.record.key),
                      current == snapshot, current.storeIdentity == snapshot.storeIdentity else {
                    throw SourceEngineError.failed(reason: "Audio access was changed or regranted during adoption.")
                }
                try Task.checkCancellation()
                try validatingPublication()
            }
            try await validatingOrigins()
            try validatingPublication()
            for snapshot in inserted {
                guard let current = try await importStore.snapshot(for: snapshot.record.key),
                      current == snapshot, current.storeIdentity == snapshot.storeIdentity else {
                    throw SourceEngineError.failed(reason: "Audio access changed while validating the reused originals.")
                }
                try Task.checkCancellation()
                try validatingPublication()
            }
            guard !isShutDown else { throw SourceEngineError.failed(reason: "The show was closed.") }
            spawn { [monitor] in await monitor.refresh(records.map(\.sourceID)) }
        } catch {
            do {
                let refused = try await importStore.discardImported(inserted)
                guard refused.isEmpty else {
                    throw SourceEngineError.failed(reason: "Audio import is blocked: \(error.localizedDescription). Cleanup preserved \(refused.count) subsequently changed access records. Review or relink the references.")
                }
            } catch let cleanup as SourceEngineError {
                throw cleanup
            } catch let cleanup {
                throw SourceEngineError.failed(reason: "Audio import is blocked: \(error.localizedDescription). Pending access cleanup also failed: \(cleanup.localizedDescription). Review or relink the references.")
            }
            throw error
        }
    }

    private func requirePending(_ token: PendingSourceImport) throws {
        try Task.checkCancellation()
        guard !isShutDown, token.owner == pendingOwner, plans[token.scan] != nil,
              pendingImports[token.id]?.token == token else {
            throw SourceEngineError.failed(reason: "The audio import was canceled, discarded, or closed.")
        }
    }

    public func forget(_ sourceIDs: [SourceID]) async {
        for id in sourceIDs { try? await store.removeRecord(for: key(id)) }
    }

    public func recordedDetails(for sourceID: SourceID) async -> FileDetails? {
        guard let record = try? await store.record(for: key(sourceID)) else { return nil }
        return WWSourcesStatusMapping.details(record.recordedIdentity?.fingerprint, path: record.lastKnownPath)
    }

    public func lastKnownFolder(for sourceID: SourceID) async -> URL? {
        guard let path = try? await store.record(for: key(sourceID))?.lastKnownPath else { return nil }
        return URL(filePath: path).deletingLastPathComponent()
    }

    public func compare(candidate url: URL, for sourceID: SourceID) async -> RelinkComparison {
        let key = key(sourceID)
        let record = try? await store.record(for: key)
        let others = activeRecords((try? await store.records(in: showID)) ?? [])
        let evaluator = RelinkEvaluator(context: context)
        let proposal = await Task.detached { evaluator.evaluate(candidate: url, for: key, record: record, otherRecords: others) }.value
        proposals[sourceID] = (url, proposal, record)
        return WWSourcesStatusMapping.comparison(recorded: record, proposal: proposal, chosenName: url.lastPathComponent, otherSourceName: sourceNames)
    }

    public func commitRelink(_ sourceID: SourceID, to url: URL, identity: IdentityStatus) async throws(SourceEngineError) -> RelinkReceipt {
        guard let stored = proposals[sourceID], stored.url == url else { throw .failed(reason: "choose the file again") }
        guard let conditional = store as? any DeviceAccessConditionalStore,
              let importing = store as? any DeviceAccessImportStore else {
            throw .failed(reason: "this access store does not support conditional relinking")
        }
        let key = key(sourceID)
        let previous: DeviceAccessRecord?
        let previousSnapshot: DeviceAccessSnapshot?
        guard activeSourceIDs?()?.contains(sourceID) != false else {
            throw .failed(reason: "the source is no longer in this show")
        }
        do {
            previousSnapshot = try await conditional.snapshot(for: key)
            previous = previousSnapshot?.record
        } catch {
            throw .failed(reason: error.localizedDescription)
        }
        guard previous?.recordedIdentity == stored.previous?.recordedIdentity,
              previous?.bookmark == stored.previous?.bookmark,
              previous?.lastKnownPath == stored.previous?.lastKnownPath,
              previous?.relinkHistory == stored.previous?.relinkHistory
        else { throw .failed(reason: "the source record changed; choose the file again") }
        let evaluator = RelinkEvaluator(context: context)
        let otherRecords: [DeviceAccessRecord]
        do {
            otherRecords = activeRecords(try await store.records(in: showID))
        } catch {
            throw .failed(reason: error.localizedDescription)
        }
        let current = evaluator.evaluate(candidate: url, for: key, record: previous, otherRecords: otherRecords)
        if let other = current.alreadyLinkedTo ?? stored.proposal.alreadyLinkedTo {
            throw .failed(reason: "this file is already used by “\(sourceNames(other))” in this show")
        }
        guard current.canApply,
              current.candidateFingerprint == stored.proposal.candidateFingerprint,
              current.candidateRaw == stored.proposal.candidateRaw,
              current.comparison == stored.proposal.comparison,
              identity == WWSourcesStatusMapping.comparison(
                  recorded: previous, proposal: current, chosenName: url.lastPathComponent,
                  otherSourceName: sourceNames
              ).acceptedIdentity
        else { throw .failed(reason: "the chosen file changed; choose it again") }
        let updated: DeviceAccessRecord
        do {
            if context.io is SystemSourceIO, let captureRawIdentity {
                updated = try await evaluator.applyConfirmed(current, to: previous, captureRawIdentity: captureRawIdentity)
            } else {
                updated = try evaluator.apply(current, to: previous, userConfirmed: true)
            }
        } catch {
            throw .failed(reason: "the chosen file can't be used")
        }
        let latest: DeviceAccessRecord?
        let latestRecords: [DeviceAccessRecord]
        do {
            latest = try await store.record(for: key)
            latestRecords = activeRecords(try await store.records(in: showID))
        } catch {
            throw .failed(reason: error.localizedDescription)
        }
        guard latest?.recordedIdentity == previous?.recordedIdentity,
              latest?.bookmark == previous?.bookmark,
              latest?.lastKnownPath == previous?.lastKnownPath,
              latest?.relinkHistory == previous?.relinkHistory
        else { throw .failed(reason: "the source record changed; choose the file again") }
        guard activeSourceIDs?()?.contains(sourceID) != false else {
            throw .failed(reason: "the source is no longer in this show")
        }
        let final = evaluator.evaluate(candidate: url, for: key, record: latest, otherRecords: latestRecords)
        if let other = final.alreadyLinkedTo {
            throw .failed(reason: "this file is already used by “\(sourceNames(other))” in this show")
        }
        guard final.canApply,
              final.candidateFingerprint == current.candidateFingerprint,
              final.comparison == current.comparison
        else { throw .failed(reason: "the chosen file changed; choose it again") }
        let applied: DeviceAccessSnapshot
        do {
            if let previousSnapshot {
                guard let replaced = try await conditional.replace(updated, matching: previousSnapshot) else {
                    throw DeviceAccessConditionalError.changed(key)
                }
                applied = replaced
            } else {
                guard let inserted = try await importing.insertNew([updated]).first else {
                    throw DeviceAccessConditionalError.changed(key)
                }
                applied = inserted
            }
        } catch {
            throw .failed(reason: error.localizedDescription)
        }
        let receipt = RelinkReceipt(sourceID: sourceID)
        previousRecords[receipt.id] = RelinkRestoration(previous: previous, applied: applied)
        _ = await tracked { [monitor] in await monitor.refresh([sourceID]) }
        return receipt
    }

    /// Explicitly confirms the original already referenced by this device-local bookmark.
    /// Metadata and the read-only raw witness are checked again before saving the confirmed baseline.
    public func confirmCurrentOriginal(_ sourceID: SourceID) async throws(SourceEngineError) {
        guard let captureRawIdentity else { throw .failed(reason: "source confirmation is unavailable") }
        guard activeSourceIDs?()?.contains(sourceID) != false else {
            throw .failed(reason: "the source is no longer in this show")
        }
        let key = key(sourceID)
        let previous: DeviceAccessRecord
        do {
            guard let record = try await store.record(for: key),
                  let bookmark = record.bookmark,
                  record.recordedIdentity?.confirmation == .provisional,
                  case let .resolved(url, stale) = context.io.resolveBookmark(bookmark),
                  !stale
            else { throw SourceEngineError.failed(reason: "choose the original again using Relink Source") }
            previous = record
            let evaluator = RelinkEvaluator(context: context)
            let others = activeRecords(try await store.records(in: showID))
            let proposal = evaluator.evaluate(candidate: url, for: key, record: record, otherRecords: others)
            if let other = proposal.alreadyLinkedTo {
                throw SourceEngineError.failed(reason: "this file is already used by “\(sourceNames(other))” in this show")
            }
            guard proposal.comparison.isExactMatch else {
                throw SourceEngineError.failed(reason: "file details changed; review the original with Relink Source")
            }
            let confirmed = try await evaluator.applyConfirmed(
                proposal, to: record, captureRawIdentity: captureRawIdentity
            )
            guard activeSourceIDs?()?.contains(sourceID) != false else {
                throw SourceEngineError.failed(reason: "the source is no longer in this show")
            }
            guard try await store.record(for: key) == previous else {
                throw SourceEngineError.failed(reason: "the source record changed; try again")
            }
            let latestOthers = activeRecords(try await store.records(in: showID))
            let final = evaluator.evaluate(
                candidate: url, for: key, record: previous, otherRecords: latestOthers
            )
            if let other = final.alreadyLinkedTo {
                throw SourceEngineError.failed(reason: "this file is already used by “\(sourceNames(other))” in this show")
            }
            guard final.canApply, final.comparison.isExactMatch else {
                throw SourceEngineError.failed(reason: "file details changed; review the original with Relink Source")
            }
            try await store.save(confirmed)
            _ = await tracked { [monitor] in await monitor.refresh([sourceID]) }
        } catch let error as SourceEngineError {
            throw error
        } catch {
            throw .failed(reason: error.localizedDescription)
        }
    }

    public func revertRelink(_ receipt: RelinkReceipt) async throws(SourceEngineError) {
        guard let restoration = previousRecords[receipt.id],
              restoration.applied.record.sourceID == receipt.sourceID else {
            throw .failed(reason: "the relink restoration receipt is unavailable")
        }
        guard let conditional = store as? any DeviceAccessConditionalStore else {
            throw .failed(reason: "this access store does not support conditional relinking")
        }
        do {
            try await conditional.replace(restoration.previous, matching: restoration.applied)
        } catch {
            throw .failed(reason: error.localizedDescription)
        }
        previousRecords[receipt.id] = nil
        let sourceID = receipt.sourceID
        _ = await tracked { [monitor] in await monitor.refresh([sourceID]) }
    }

    /// Current snapshots for `sourceIDs`, then again whenever the monitor changes. The observing task
    /// holds the engine only briefly (never while waiting), so dropping the engine or canceling the
    /// consumer ends it; `shutdown()` finishes the stream.
    public nonisolated func observe(_ sourceIDs: Set<SourceID>) -> AsyncStream<[SourceID: SourceStatusSnapshot]> {
        let (stream, continuation) = AsyncStream<[SourceID: SourceStatusSnapshot]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await self?.beginObserving(sourceIDs, id: id, continuation: continuation)
            while !Task.isCancelled {
                guard let signal = self?.publish(sourceIDs, id: id) else { break }
                await signal.wait()
            }
            continuation.finish()
            self?.observers[id] = nil
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private func beginObserving(_ ids: Set<SourceID>, id: UUID, continuation: AsyncStream<[SourceID: SourceStatusSnapshot]>.Continuation) async {
        guard !isShutDown else {
            continuation.finish()
            return
        }
        observers[id] = (continuation, nil)
        syncSetting()
        _ = await tracked { [monitor] in await monitor.refresh(Array(ids)) }
    }

    /// Yields the current snapshot and returns the signal that fires on the next monitor change, or nil
    /// when the stream is over.
    private func publish(_ ids: Set<SourceID>, id: UUID) -> WakeSignal? {
        guard !isShutDown, let observer = observers[id] else { return nil }
        observer.continuation.yield(snapshots(ids))
        let signal = WakeSignal()
        let monitor = monitor
        withObservationTracking {
            _ = monitor.observations
            _ = monitor.refreshFailures
            _ = monitor.setting
        } onChange: {
            signal.fire()
        }
        observers[id] = (observer.continuation, signal)
        return signal
    }

    private func snapshots(_ ids: Set<SourceID>) -> [SourceID: SourceStatusSnapshot] {
        Dictionary(uniqueKeysWithValues: ids.map { id in
            var snapshot = WWSourcesStatusMapping.snapshot(monitor.observations[id])
            if let error = monitor.refreshFailures[id] {
                snapshot.access = .unknown(reason: "Couldn't refresh source access (\(error.domain), \(error.code)). Refresh to try again.")
            }
            return (id, snapshot)
        })
    }

    public func refresh(_ sourceIDs: [SourceID]) async {
        _ = await tracked { [monitor] in await monitor.refresh(sourceIDs) }
    }

    public func perform(_ action: TransferAction, on sourceID: SourceID) async {
        _ = await tracked { [monitor] in
            switch action {
            case .download: await monitor.makeAvailable(sourceID)
            case .retry: await monitor.retryTransfer(sourceID)
            case .cancel: await monitor.cancelTransfer(sourceID)
            case .pause, .resume: break
            }
        }
    }
}

/// A one-shot wake-up that may fire from any thread, before or after `wait()`, or on cancellation.
final class WakeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var continuation: CheckedContinuation<Void, Never>?

    func fire() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            guard !fired else { return nil }
            fired = true
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume()
    }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock {
                    if fired { return true }
                    self.continuation = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            fire()
        }
    }
}
