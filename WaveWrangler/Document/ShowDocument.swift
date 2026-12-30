import AppKit
import Synchronization
import SwiftUI
import UniformTypeIdentifiers
import WWCore
import WWPersistence

/// One app-wide lane bounds document publication and orders it with background recovery work.
enum ShowPersistenceLane {
    private static let queue = DispatchQueue(label: "com.brandonmartinez.wavewrangler.document-persistence", qos: .userInitiated)
    private static let lock = NSLock()

    static func perform<T>(_ work: () throws -> T) rethrows -> T {
        try lock.withLock(work)
    }

    static func enqueue(_ work: @escaping @Sendable () -> Void) {
        queue.async { perform(work) }
    }

    static func finishRecovery(_ work: () throws -> Void) rethrows {
        try queue.sync { try perform(work) }
    }
}

private final class ShowSaveSnapshot: Sendable {
    struct Result {
        var candidate: EncodedDocument?
        var catalog: ShowCatalog?
        var receipt: PublicationReceipt?
        var checkpointScope: EditCheckpointScope?
        var candidateIsOnDisk = false
    }

    let draft: ShowCatalogDraft
    let identity: UUID
    let revision: Int
    let publicationID = UUID()
    let key: DocumentKey
    let target: PublicationTarget
    let retainPrior: Bool
    let allowsInteraction: Bool
    let originalURL: URL?
    let checkpointScope: EditCheckpointScope
    let recovery: RecoveryStore
    let hooks: any PublicationHooks
    let beforeEncoding: (@Sendable () -> Void)?
    let result = Mutex(Result())

    init(draft: ShowCatalogDraft, identity: UUID, revision: Int, key: DocumentKey, target: PublicationTarget,
         retainPrior: Bool, allowsInteraction: Bool, originalURL: URL?, checkpointScope: EditCheckpointScope, recovery: RecoveryStore,
         hooks: any PublicationHooks, beforeEncoding: (@Sendable () -> Void)?) {
        self.draft = draft
        self.identity = identity
        self.revision = revision
        self.key = key
        self.target = target
        self.retainPrior = retainPrior
        self.allowsInteraction = allowsInteraction
        self.originalURL = originalURL
        self.checkpointScope = checkpointScope
        self.recovery = recovery
        self.hooks = hooks
        self.beforeEncoding = beforeEncoding
    }
}

/// The portable show document (`.wwshow`).
///
/// Persistence contract (WW-009 C3–C6):
/// - **Publication** runs through `DocumentPublisher` inside our `writeSafely` override with
///   `AlreadyCoordinated` (NSDocument's save is already a coordinated write): P1 candidate validated → P2
///   validated prior retained in the device-local recovery store → P3 base check against the exact bytes
///   this document read/published (another writer ⇒ conflict, nothing overwritten, candidate preserved) →
///   stock `super.writeSafely` safe-save (P4 is inside AppKit and not separately interruptible) → P5/P6
///   independent read-back of the published bytes. Only then is the save adopted and acknowledged to the
///   library (P7).
/// - **Autosave ON/configurable/OFF**: the actual enabled flag is consulted at `autosavesInPlace`,
///   `scheduleAutosaving()` and every `autosave(withImplicitCancellability:)` entry. OFF never schedules,
///   completes queued automatic requests with a cancellation (never a success-shaped `nil`), keeps the
///   document dirty and makes AppKit use its ordinary Save / Don't Save / Cancel review on Close and Quit
///   (`autosavesInPlace == false`). Explicit Save always uses the real file type.
/// - **C2b edit checkpoints** are written at quiescence when a verified publication is not expected within
///   1.5 s of the last edit (ON only) and offered for restore when the document is reopened.
@objc(ShowDocument)
final class ShowDocument: NSDocument {
    let store: ShowDocumentStore
    lazy var mixerTransactions = MixerDocumentTransactions(document: self)
    lazy var exportJobs = EpisodeExportService(document: self)
    lazy var exportInterface = EpisodeExportPresentation(document: self)
    private var libraryController: NSWindowController?
    weak var libraryWindow: NSWindow?
    let status = DocumentStatusModel()
    private let coder = ShowCatalogCoder()
    nonisolated private let packageWrapper = Mutex<FileWrapper?>(nil)
    /// Publication of the last coherent value read or verified on disk (`nil` for a new document).
    /// `revision` is only an ordering hint; the publication ID and checksum identify what is on disk.
    private(set) var publication: PublicationStamp?
    private(set) var lastSaveFailure: (any Error)?

    var saveFailureDetails: String? {
        guard let lastSaveFailure else { return nil }
        var lines: [String] = []
        if let failure = lastSaveFailure as? PublicationError {
            lines.append(String(describing: failure))
        }
        var current: NSError? = lastSaveFailure as NSError
        for _ in 0..<4 {
            guard let error = current else { break }
            lines.append("\(error.domain) (\(error.code)): \(error.localizedDescription)")
            if let reason = error.localizedFailureReason { lines.append(reason) }
            if let recovery = error.localizedRecoverySuggestion { lines.append(recovery) }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return lines.joined(separator: "\n\n")
    }
    /// Exact identity of the bytes this document last read or verified: the expected base for in-place saves.
    private var onDiskBase: RevisionFingerprint?
    private var nativeSaveBaseURL: URL?
    private(set) var checkpointScope: EditCheckpointScope = .untitled
    /// Only immutable inputs and synchronized results cross AppKit's writing-thread boundary.
    nonisolated private let writingSnapshot = Mutex<ShowSaveSnapshot?>(nil)
    private var saveChangeCount: (token: Any, operation: NSDocument.SaveOperationType)?
    private var checkpointInFlight = false
    private var persistenceClosed = false
    private var scheduler: QuiescenceScheduler?
    private struct SaveRequest {
        let url: URL
        let typeName: String
        let operation: NSDocument.SaveOperationType
        let captureNativeState: Bool
        let completion: (Error?) -> Void
    }
    private var saveRequests: [SaveRequest] = []
    private var preparedAutosaves = 0
    /// Offered C2b records whose Restore is currently in effect (Undo of the Restore removes the record again).
    /// They stay on disk until a verified publication that contains the restore, or an explicit Don't Save,
    /// resolves them, so a crash right after Restore loses nothing.
    private var restoredOfferURLs: Set<URL> = []
    /// Offered records opened as a separate copy (kept until that copy is saved) or hidden by the user.
    private var setAsideOfferURLs: Set<URL> = []
    /// Set on a separate copy opened from another show's offer: its first verified save resolves those records.
    private var resolvesOffer: OfferResolution?

    var revision: Int { publication?.revision ?? 0 }
    /// AppKit's file-relative getters can wait for asynchronous file access. Presentation uses the
    /// captured location until AppKit completes its bookkeeping; it is not publication authority.
    var presentedFileURL: URL? {
        if let snapshot = writingSnapshot.withLock({ $0 }) { return snapshot.originalURL }
        return fileURL
    }

    var hasUnsavedModelChanges: Bool {
        if writingSnapshot.withLock({ $0 != nil }) { return true }
        return isDocumentEdited
    }
    /// Resident episodes from the last independently verified publication; `verifiedCatalog` owns complete
    /// membership. Live inspection never treats the mutable in-memory model as persisted truth.
    private var verifiedPackageModel: ShowDocumentModel?
    private(set) var verifiedCatalog: ShowCatalog?
    private var verifiedCatalogIdentity: UUID?
    private var verifiedEpisodes: [EpisodeID: Episode] = [:]
    private(set) var verifiedModel: ShowDocumentModel? {
        get {
            if let verifiedCatalog {
                return verifiedCatalog.header.operationModel(episodes: verifiedCatalog.episodes.compactMap { verifiedEpisodes[$0.id] })
            }
            return verifiedPackageModel
        }
        set {
            verifiedCatalog = nil
            verifiedCatalogIdentity = nil
            verifiedEpisodes = [:]
            verifiedPackageModel = newValue
        }
    }

    func releaseVerifiedEpisode(_ id: EpisodeID) { verifiedEpisodes[id] = nil }

    func ensureVerifiedEpisodeLoaded(_ id: EpisodeID, resident: Episode? = nil,
                                     record: StoredCatalogEpisode? = nil) async throws {
        try Task.checkCancellation()
        guard !persistenceClosed else { throw CancellationError() }
        guard store.pinnedEpisodeIDs.contains(id) else { return }
        guard let catalog = verifiedCatalog, let stored = catalog.episode(id),
              verifiedEpisodes[id] == nil else { return }
        if record == stored, let resident, store.pinnedEpisodeIDs.contains(id) {
            verifiedEpisodes[id] = resident
            return
        }
        let header = catalog.header
        let decoded = try await ShowCatalogWork.perform { try stored.load(in: header) }
        try Task.checkCancellation()
        guard verifiedCatalog?.episode(id) == stored, verifiedCatalog?.header == header,
              store.pinnedEpisodeIDs.contains(id) else { throw CancellationError() }
        verifiedEpisodes[id] = decoded
    }

    private func adoptVerifiedCatalog(_ catalog: ShowCatalog, captured: ShowCatalogRevision? = nil) {
        verifiedPackageModel = nil
        verifiedCatalog = catalog
        verifiedCatalogIdentity = captured?.identity ?? store.catalogIdentity
        verifiedEpisodes = [:]
        for revision in captured?.episodes ?? [] where store.pinnedEpisodeIDs.contains(revision.summary.id) {
            if let episode = revision.resident { verifiedEpisodes[episode.id] = episode }
        }
    }

    /// Only a clean, last independently decoded on-disk publication can be proposed to the
    /// app-owned open-show binding. The binding additionally checks registration and rereads disk.
    var currentSourcePublication: (url: URL, model: ShowDocumentModel, catalog: ShowCatalog?, base: RevisionFingerprint)? {
        guard writingSnapshot.withLock({ $0 == nil }), !isAwaitingFormatUpdate, !isDocumentEdited,
              let url = fileURL, let model = verifiedModel, let base = onDiskBase,
              publication == base.publication,
              verifiedCatalog == nil ? store.residentModel == model : store.catalogIdentity == verifiedCatalogIdentity
        else { return nil }
        return (url.standardizedFileURL, model, verifiedCatalog, base)
    }

    /// App-owned editing policy; AppKit also calls its native getter from background versioning workers.
    var isViewingForEditing: Bool {
        #if DEBUG
        if debugViewingMode { return true }
        #endif
        return isInViewingMode
    }

    #if DEBUG
    var debugViewingMode = false

    /// Debug-only fault injection at the C3 boundaries (native holdout runner); `nil` in normal use.
    static var debugPublicationHooks: (any PublicationHooks)?
    /// Debug-only replacement for the shared library acknowledgment (native holdout runner).
    static var debugLibraryAcknowledger: (@MainActor (ShowID, String, PublicationStamp) async -> Void)?
    /// Debug-only fault injection for the format update (#159, `-WWUITestFailFormatUpdate`); `nil` in normal use.
    static var debugFormatUpdateHooks: (any PublicationHooks)?
    /// Debug-only: runs before a show file is decoded (F-OLDER-BAD seeds an M1-era recovery checkpoint for it).
    static var debugBeforeRead: (@MainActor (URL) -> Void)?
    /// Holds the completion boundary without blocking live editing (slow-save regression coverage).
    static var debugBeforeSaveCompletion: (@MainActor () async -> Void)?
    /// Runs on the persistence lane, after AppKit has released user interaction.
    static var debugBeforeSaveEncoding: (@Sendable () -> Void)?
    static var debugBeforeCheckpointEncoding: (@Sendable () -> Void)?

    #endif
    /// ST-11: after a failed save with autosave ON, WaveWrangler retries automatically at most this often.
    static var saveRetryInterval: TimeInterval = 30
    /// The pending automatic retry after a failed save (ST-11). While it's pending, the failure state stays visible
    /// (edits and edit checkpoints don't flip it back to "Edited") and no other automatic attempt is made.
    private var saveRetry: DispatchWorkItem?
    /// D5: the exact bytes of a publication whose acknowledgment is uncertain. Its retry first checks whether these
    /// bytes are on disk and, if so, adopts them (verified by decoding) instead of republishing against a stale base.
    private var uncertainCandidate: Data?
    private var uncertainRevision: ShowCatalogRevision?
    /// ST-16 "Save a Copy Elsewhere…" in progress: set while its save panel and save run.
    private var copyElsewhere: CopyElsewhereRequest?
    /// Suspends automatic saves of the original while Save a Copy Elsewhere… runs (#197 review).
    private var copyRetryGate = CopyElsewhereRetryGate()
    var documentKey: DocumentKey { .show(store.residentModel.show.id) }
    /// #159: the exact older-format bytes this document read; the update's "unchanged" check compares against them.
    private var formatUpdateOriginal: Data?
    /// #159: the D14 sheet is still to be shown (once, after the window's first frame).
    var formatUpdatePromptPending = false
    /// #159: an older-format show is open read-only until its update has published (D14/D15).
    var isAwaitingFormatUpdate: Bool { status.formatUpdate != nil }
    private var gate: AutosaveGate { PersistenceEnvironment.autosaveGate }
    private var recovery: RecoveryStore { PersistenceEnvironment.recovery }

    override init() {
        let interval = OpenSignposts.begin("document.init")
        defer { OpenSignposts.end(interval) }
        store = ShowDocumentStore(model: .untitled())
        super.init()
        store.document = self
        store.enableDemandDrivenEditing()
        let mixerUndo = MixerUndoManager()
        mixerUndo.document = self
        undoManager = mixerUndo
        // Ensures preference changes written directly to UserDefaults (Settings) reach the autosave gate.
        _ = AutosavePolicyController.shared
        scheduler = QuiescenceScheduler(
            gate: PersistenceEnvironment.autosaveGate,
            queue: .main,
            onSkipped: { [weak self] in
                MainActor.assumeIsolated { self?.noteAutosaveSkipped() }
            },
            work: { [weak self] work in
                MainActor.assumeIsolated { self?.performQuiescentWork(work) }
            }
        )
    }

    /// Dynamic by design: while autosave is OFF, AppKit treats documents as non-autosaving, so Close and
    /// Quit present the native Save / Don't Save / Cancel decision instead of autosaving.
    override class var autosavesInPlace: Bool { PersistenceEnvironment.autosaveGate.isEnabled }
    override class var writableTypes: [String] { [DocumentTypes.show] }

    override func makeWindowControllers() {
        let interval = OpenSignposts.begin("document.makeWindowControllers")
        defer { OpenSignposts.end(interval) }
        guard let episode = store.episodeSummaries.first else {
            LibraryWindowController.show(document: self)
            return
        }
        addWindowController(EpisodeWindowController(store: store, episodeID: episode.id))
    }

    override func restoreWindow(
        withIdentifier identifier: NSUserInterfaceItemIdentifier, state: NSCoder,
        completionHandler: @escaping @Sendable (NSWindow?, (any Error)?) -> Void
    ) {
        guard state.containsValue(forKey: EpisodeWindowController.episodeStateKey) else {
            super.restoreWindow(withIdentifier: identifier, state: state, completionHandler: completionHandler)
            return
        }
        guard let episode = EpisodeWindowController.restoredEpisode(from: state, in: store) else {
            completionHandler(nil, nil)
            return
        }
        if let existing = windowControllers.compactMap({ $0 as? EpisodeWindowController }).first(where: {
            $0.window?.identifier == identifier && $0.state.boundEpisodeID == episode
                && !$0.state.mixerPresentation.isClosed
        }) {
            completionHandler(existing.window, nil)
            return
        }
        let controller = EpisodeWindowController(store: store, episodeID: episode)
        if identifier.rawValue.hasPrefix("ww.episode.") { controller.window?.identifier = identifier }
        addWindowController(controller)
        completionHandler(controller.window, nil)
    }

    /// A windowless controller keeps a browsed show in NSDocument's normal save/quit lifecycle
    /// when its last episode editor closes. It never creates a hidden NSWindow.
    func retainForLibrary(in window: NSWindow?) {
        libraryWindow = window
        guard libraryController == nil else { return }
        let controller = NSWindowController(window: nil)
        libraryController = controller
        addWindowController(controller)
    }

    override var windowForSheet: NSWindow? {
        super.windowForSheet ?? libraryWindow
    }

    @discardableResult
    func openEpisode(_ id: EpisodeID, inNewWindow: Bool = false) -> EpisodeWindowController? {
        guard store.containsEpisode(id) else { return nil }
        if !inNewWindow, let existing = windowControllers.compactMap({ $0 as? EpisodeWindowController })
            .first(where: { $0.state.boundEpisodeID == id && !$0.state.mixerPresentation.isClosed }) {
            existing.showWindow(nil)
            existing.window?.deminiaturize(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return existing
        }
        let controller = EpisodeWindowController(store: store, episodeID: id)
        addWindowController(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }

    // Reading stays on the main thread. Writing uses only the captured snapshot, never the live store.
    override class func canConcurrentlyReadDocuments(ofType typeName: String) -> Bool { false }

    override func canAsynchronouslyWrite(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType) -> Bool {
        writingSnapshot.withLock { $0?.allowsInteraction == true }
    }

    // MARK: - Reading

    override func read(from url: URL, ofType typeName: String) throws {
        let interval = OpenSignposts.begin("document.read")
        defer { OpenSignposts.end(interval) }
        let data = try LocalFileOperations().read(url)
        try MainActor.assumeIsolated {
            #if DEBUG
            Self.debugBeforeRead?(url)
            #endif
            let scope = EditCheckpointScope(location: url)
            try load(data, url: url, checkpointScope: scope)
            nativeSaveBaseURL = url.standardizedFileURL
            checkpointScope = scope
        }
        if ShowPackage.isSnapshot(data) {
            try packageWrapper.withLock { $0 = try ShowPackage.fileWrapper(for: data) }
        } else {
            packageWrapper.withLock { $0 = nil }
        }
    }
    override func read(from data: Data, ofType typeName: String) throws {
        try MainActor.assumeIsolated {
            try load(data, url: nil, checkpointScope: .untitled)
            nativeSaveBaseURL = nil
            checkpointScope = .untitled
        }
    }

    private func load(_ data: Data, url: URL?, checkpointScope: EditCheckpointScope) throws {
        _ = try ShowPackage.storageVersion(of: data)
        if RevisionFingerprint(of: data).schemaVersion.map({ $0 < SchemaVersion.show }) == true {
            let decoded: DecodedDocument<ShowDocumentModel>
            do { decoded = try ShowCatalogMigration.preview(data) }
            catch let error as PersistenceError {
                if case .unknownNewerSchema = error { throw error }
                let opener = DocumentOpener(coder: ShowPackageCoder(), coordination: AlreadyCoordinated(), recovery: recovery,
                    recoveryDecode: ShowCatalogMigration.preview)
                throw DocumentRecoveryOffer.error(for: error, candidates: opener.candidates(url: url, key: nil))
            }
            store.replaceLoadedModel(decoded.payload)
            verifiedModel = decoded.payload
            publication = decoded.publication
            onDiskBase = RevisionFingerprint(of: data)
            status.set(.clean(revision: decoded.revision))
            formatUpdateOriginal = data
            formatUpdatePromptPending = true
            status.setFormatUpdate(.needed)
            scheduleAfterFirstFrame()
            return
        }
        if try ShowPackage.storageVersion(of: data) == 2 {
            let opener = DocumentOpener(coder: coder, coordination: AlreadyCoordinated(), recovery: recovery,
                                        identityOf: { .show($0.header.show.id) },
                                        recoveryDecode: ShowCatalogMigration.recoveryCatalog)
            switch opener.outcome(for: data, url: url) {
            case let .editable(document, fingerprint):
                formatUpdateOriginal = nil
                formatUpdatePromptPending = false
                status.setFormatUpdate(nil)
                store.replaceLoadedCatalog(document.payload)
                adoptVerifiedCatalog(document.payload)
                publication = document.publication
                onDiskBase = fingerprint
                status.set(.clean(revision: document.revision))
                setAsideEditCheckpoints(scope: checkpointScope)
                scheduleAfterFirstFrame()
                return
            case let .refusedNewerFormat(found, supported, _):
                throw PersistenceError.unknownNewerSchema(found: found, supported: supported)
            case let .damaged(error, candidates):
                throw DocumentRecoveryOffer.error(for: error, candidates: candidates)
            default:
                throw PersistenceError.malformed("The indexed show could not be opened")
            }
        }
        // Version-1 packages remain read-only until the user consents to indexed storage.
        let opener = DocumentOpener(coder: ShowPackageCoder(), coordination: AlreadyCoordinated(), recovery: recovery,
            recoveryDecode: ShowCatalogMigration.preview)
        let outcome = OpenSignposts.measure("document.decode") { opener.outcome(for: data, url: url) }
        switch outcome {
        case let .editable(document, fingerprint):
            formatUpdateOriginal = nil
            formatUpdatePromptPending = false
            status.setFormatUpdate(nil)
            store.replaceLoadedModel(document.payload)
            verifiedModel = document.payload
            publication = document.publication
            onDiskBase = fingerprint
            status.set(.clean(revision: document.revision))
            if url != nil {
                formatUpdateOriginal = data
                formatUpdatePromptPending = true
                status.setFormatUpdate(.needed)
                scheduleAfterFirstFrame()
                return
            }
            // Queue before any new checkpoint or save cleanup can remove the prior session's records.
            setAsideEditCheckpoints(scope: checkpointScope)
            // Evidence-only and presentation work runs after the window's first frame (SCALE-001 cold open):
            // the provider-version inspection and the C2b offer scan. Nothing is decided from them before that:
            // the offer's actions re-check against disk, and a save never depends on either.
            scheduleAfterFirstFrame()
        case let .refusedNewerFormat(found, supported, _):
            // Refuse with reason; nothing is ever written to a newer document.
            throw PersistenceError.unknownNewerSchema(found: found, supported: supported)
        case .needsMigration:
            throw PersistenceError.malformed("No registered upgrade for this show package")
        case let .damaged(error, candidates):
            throw DocumentRecoveryOffer.error(for: error, candidates: candidates)
        case let .unreadable(kind, detail, _):
            throw CocoaError(kind == .permissionDenied ? .fileReadNoPermission : .fileReadUnknown,
                             userInfo: [NSLocalizedFailureReasonErrorKey: detail])
        }
    }

    // MARK: - Writing

    override func revertToSaved(_ sender: Any?) {
        guard mixerTransactions.needsBarrier else {
            super.revertToSaved(sender)
            return
        }
        Task { @MainActor in
            do {
                try await mixerTransactions.barrier(replacingInstances: true) {
                    self.revertActionCaptured(sender)
                }
            } catch { presentError(error) }
        }
    }

    private func revertActionCaptured(_ sender: Any?) { super.revertToSaved(sender) }

    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        guard !mixerTransactions.needsBarrier else {
            throw CocoaError(.fileReadUnknown, userInfo: [
                NSLocalizedFailureReasonErrorKey: "Finish the Audio Unit capture barrier before reverting this show."
            ])
        }
        try super.revert(toContentsOf: url, ofType: typeName)
    }

    nonisolated override func data(ofType typeName: String) throws -> Data {
        if let snapshot = writingSnapshot.withLock({ $0 }) {
            guard let candidate = snapshot.result.withLock({ $0.candidate }) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [
                    NSLocalizedFailureReasonErrorKey: "The save snapshot has not been encoded."
                ])
            }

            return candidate.data
        }
        guard Thread.isMainThread else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedFailureReasonErrorKey: "A captured document snapshot is required before writing."
            ])
        }
        return try MainActor.assumeIsolated {
            return try coder.encodeDocument(store.captureCatalog().resolved(), revision: revision + 1, publicationID: UUID()).data
        }
    }

    nonisolated override func fileWrapper(ofType typeName: String) throws -> FileWrapper {
        let data = try data(ofType: typeName)
        return try packageWrapper.withLock { prior in
            let wrapper = try ShowPackage.fileWrapper(for: data, reusing: prior)
            prior = wrapper
            return wrapper
        }
    }

    override func save(withDelegate delegate: Any?, didSave didSaveSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        guard let url = fileURL, let typeName = fileType, onDiskBase != nil,
              nativeSaveBaseURL == url.standardizedFileURL,
              !isInViewingMode, !isLocked else {
            super.save(withDelegate: delegate, didSave: didSaveSelector, contextInfo: contextInfo)
            return
        }
        // The coordinated publisher, not package timestamps, decides whether the saved base changed.
        // This native entry retains editor commits, activity serialization, error sheets and delegate replies.
        super.save(to: url, ofType: typeName, for: .saveOperation,
                   delegate: delegate, didSave: didSaveSelector, contextInfo: contextInfo)
    }

    override func save(
        to url: URL,
        ofType typeName: String,
        for saveOperation: NSDocument.SaveOperationType,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let isAutomatic = saveOperation == .autosaveInPlaceOperation || saveOperation == .autosaveElsewhereOperation
            || saveOperation == .autosaveAsOperation
        let request = SaveRequest(url: url, typeName: typeName, operation: saveOperation,
                                  captureNativeState: !isAutomatic || preparedAutosaves == 0, completion: completionHandler)
        saveRequests.append(request)
        if saveRequests.count == 1 { performSave(request) }
    }

    private func performSave(_ request: SaveRequest) {
        let completion: (Error?) -> Void = { [self] error in
            request.completion(error)
            saveRequests.removeFirst()
            if let next = saveRequests.first {
                Task { @MainActor in performSave(next) }
            }
        }
        if request.captureNativeState && mixerTransactions.needsBarrier {
            Task { @MainActor in
                do {
                    try await mixerTransactions.captureForSave()
                    saveCaptured(to: request.url, ofType: request.typeName, for: request.operation, completionHandler: completion)
                } catch { completion(error) }
            }
        } else {
            // Preserve AppKit's active autosave/file-access context when no asynchronous capture is needed.
            saveCaptured(to: request.url, ofType: request.typeName, for: request.operation, completionHandler: completion)
        }
    }

    private func saveCaptured(
        to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType,
        completionHandler: @escaping (Error?) -> Void
    ) {
        // The model is already current (edits apply live); end any coalesced burst so that an edit made
        // after this save registers new undo and marks the document dirty again.
        store.endCoalescing()
        // #159: nothing writes the older show's file, or adopts another one, before its update has published.
        guard FormatUpdatePolicy.allowsSave(status.formatUpdate, adoptsPublication: Self.adoptsPublication(saveOperation),
                                            toOwnFile: url.standardizedFileURL == fileURL?.standardizedFileURL) else {
            completionHandler(formatUpdateSaveRefusal())
            return
        }

        if let request = copyElsewhere, saveOperation == .saveAsOperation {
            saveCopy(request, to: url, ofType: typeName, completionHandler: completionHandler)
            return
        }
        let candidateRevision = store.captureRevision()
        let snapshot = prepareSaveSnapshot(state: candidateRevision, revision: revision + 1,
                                           to: url, operation: saveOperation, allowsInteraction: true)
        saveChangeCount = (changeCountToken(for: saveOperation), saveOperation)
        let adopts = Self.adoptsPublication(saveOperation)
        if adopts { status.set(.saving) }
        let restoredAtSaveStart = restoredOfferURLs
        let nativeDate: (prior: Date?, observed: Date)?
        do {
            if Self.autosavesInPlace, case .inPlace = snapshot.target,
               nativeSaveBaseURL == url.standardizedFileURL {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                guard let observed = attributes[.modificationDate] as? Date else {
                    throw CocoaError(.fileReadUnknown)
                }
                // This is AppKit's versioning preflight, not publication authority. The captured
                // expected base is still checked against fresh bytes before any write.
                nativeDate = (fileModificationDate, observed)
                fileModificationDate = observed
            } else {
                nativeDate = nil
            }
        } catch {
            finishSave(saveOperation: saveOperation, adopts: adopts, error: error, snapshot: snapshot,
                       candidateRevision: candidateRevision, restoredAtSaveStart: restoredAtSaveStart)
            completionHandler(error)
            return
        }
        super.save(to: url, ofType: typeName, for: saveOperation) { [weak self] error in
            guard let self else { return completionHandler(error) }
            let finish = {
                if error != nil, let nativeDate, self.fileURL?.standardizedFileURL == url.standardizedFileURL,
                   self.fileModificationDate == nativeDate.observed {
                    self.fileModificationDate = nativeDate.prior
                }
                self.finishSave(saveOperation: saveOperation, adopts: adopts, error: error, snapshot: snapshot,
                                candidateRevision: candidateRevision, restoredAtSaveStart: restoredAtSaveStart)
                completionHandler(error)
            }
            #if DEBUG
            if let hold = Self.debugBeforeSaveCompletion {
                Task { @MainActor in
                    await hold()
                    finish()
                }
                return
            }
            #endif
            finish()
        }
    }

    private func prepareSaveSnapshot(
        state: ShowCatalogRevision, revision: Int, to url: URL, operation: NSDocument.SaveOperationType,
        allowsInteraction: Bool
    ) -> ShowSaveSnapshot {
        let inPlace = (operation == .saveOperation || operation == .autosaveInPlaceOperation)
            && url.standardizedFileURL == fileURL?.standardizedFileURL
        let target: PublicationTarget = inPlace
            ? onDiskBase.map { .inPlace(expectedBase: $0) } ?? .newLocation
            : .saveAs(replacingExisting: true)
        var hooks: any PublicationHooks = NoPublicationHooks()
        var beforeEncoding: (@Sendable () -> Void)?
        #if DEBUG
        hooks = Self.debugPublicationHooks ?? hooks
        if let offline = hooks as? UITestOfflineHooks { hooks = offline.forPublication(to: url) }
        beforeEncoding = Self.debugBeforeSaveEncoding
        #endif
        let snapshot = ShowSaveSnapshot(
            draft: state.captured(archiveOwner: verifiedCatalog), identity: state.identity,
            revision: revision, key: .show(state.header.show.id), target: target,
            retainPrior: inPlace, allowsInteraction: allowsInteraction, originalURL: fileURL, checkpointScope: checkpointScope, recovery: recovery,
            hooks: hooks, beforeEncoding: beforeEncoding)
        writingSnapshot.withLock { $0 = snapshot }
        return snapshot
    }

    /// Publishes `expected` through the ordinary C3 NSDocument path and reports success only after the
    /// document's independent read-back verification has completed. A newer edit supersedes the request.
    func persistExpectedModel(
        _ expected: ShowDocumentModel,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        guard store.residentModel == expected else {
            completion(.failure(CocoaError(.userCancelled)))
            return
        }
        guard let url = fileURL else {
            completion(.failure(CocoaError(.fileNoSuchFile)))
            return
        }
        save(to: url, ofType: fileType ?? DocumentTypes.show, for: .saveOperation) { [weak self] error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let error {
                    completion(.failure(error))
                } else if self.store.residentModel != expected || !self.status.saveStatus.state.isVerifiedOnDisk {
                    completion(.failure(CocoaError(.userCancelled)))
                } else {
                    completion(.success(()))
                }
            }
        }
    }

    /// Only these operations make the written file *this* document's on-disk revision. Save To (export) and
    /// autosave-elsewhere copies never become the base for later in-place saves.
    nonisolated static func adoptsPublication(_ operation: NSDocument.SaveOperationType) -> Bool {
        switch operation {
        case .saveOperation, .saveAsOperation, .autosaveInPlaceOperation: true
        case .saveToOperation, .autosaveElsewhereOperation, .autosaveAsOperation: false
        @unknown default: false
        }
    }

    private func finishSave(
        saveOperation: NSDocument.SaveOperationType, adopts: Bool, error: Error?, snapshot: ShowSaveSnapshot, candidateRevision: ShowCatalogRevision,
        restoredAtSaveStart: Set<URL>
    ) {
        let result = snapshot.result.withLock { $0 }
        let receipt = result.receipt
        let candidateBytes = result.candidate?.data
        saveChangeCount = nil
        writingSnapshot.withLock { $0 = nil }
        if error == nil, adopts, let receipt {
            lastSaveFailure = nil
            cancelSaveRetry()
            uncertainCandidate = nil
            uncertainRevision = nil
            publication = receipt.publication
            onDiskBase = receipt.fingerprint
            nativeSaveBaseURL = receipt.url.standardizedFileURL
            if let scope = result.checkpointScope { checkpointScope = scope }
            if let catalog = result.catalog {
                adoptVerifiedCatalog(catalog, captured: candidateRevision)
                store.adoptArchives(catalog, captured: candidateRevision)
            }
            // #87: AppKit only marks an autosave in place as "autosaved"; clear "— Edited" exactly when the verified
            // publication holds the current model. Edits made during the save keep the document (and status) edited.
            let isAutosaveInPlace = saveOperation == .autosaveInPlaceOperation
            // #87 / M1 gate (T26): AppKit's own token update for an autosave in place clears the change count but keeps
            // its "recent changes", which keep "— Edited" beside the title; only `.changeCleared` resets them (measured:
            // `isDocumentEdited` is already false here). So clear exactly when the verified publication holds the
            // current model, whatever `isDocumentEdited` says.
            if isAutosaveInPlace,
               EditedStatePolicy.clearsEditedState(after: .autosaveInPlace, verified: true, publishedEqualsCurrent: store.catalogIdentity == snapshot.identity) {
                updateChangeCount(.changeCleared)
            }
            #if DEBUG
            if isAutosaveInPlace { traceEditedState("finishSave autosaveInPlace") }
            #endif
            if !isDocumentEdited, store.catalogIdentity == snapshot.identity {
                scheduler?.cancelPending()
                discardEditCheckpointsInBackground(for: snapshot.key, scope: snapshot.checkpointScope)
            }
            resolveOfferRecordsAfterVerifiedSave(
                restoredAtSaveStart: restoredAtSaveStart, publishedEqualsCurrent: store.catalogIdentity == snapshot.identity
            )
            if store.catalogIdentity != snapshot.identity || (isAutosaveInPlace && isDocumentEdited) {
                status.set(.edited(autosaveEnabled: gate.isEnabled))
                scheduler?.reschedulePending()
            } else {
                status.set(.saved(revision: receipt.revision, at: receipt.verifiedAt))
            }
            acknowledgeToLibrary(receipt.publication)
        } else if let error {
            lastSaveFailure = error
            if let publicationError = error as? PublicationError {
                status.set(DocumentSaveState.from(publicationError, retainedRevision: publication?.revision))
            } else if (error as NSError).domain == NSCocoaErrorDomain, (error as NSError).code == NSUserCancelledError {
                status.set(gate.isEnabled ? .canceled : .autosaveSkipped)
            } else if result.candidateIsOnDisk {
                // The candidate is on disk although the save reported an error: never "failed, retained".
                status.set(.acknowledgmentUncertain(message: error.localizedDescription))
            } else {
                status.set(.saveFailed(retainedRevision: publication?.revision, kind: WriteFailureKind(classifying: error), message: error.localizedDescription))
            }
            // C2b: a failed or uncertain automatic publication still leaves an edit checkpoint (ON only).
            if saveOperation == .autosaveInPlaceOperation || saveOperation == .autosaveElsewhereOperation { writeEditCheckpoint() }
            if case .acknowledgmentUncertain = status.saveStatus.state {
                uncertainCandidate = candidateBytes
                uncertainRevision = candidateRevision
            }
            // ST-11: with autosave ON, a failed save is retried automatically (at most every `saveRetryInterval`).
            if gate.isEnabled, isDocumentEdited, status.saveStatus.state.isAutomaticallyRetryable { scheduleSaveRetry() }
        }
    }

    /// P7: the library learns of a verified publication (only after coherent disk truth).
    private func acknowledgeToLibrary(_ publication: PublicationStamp) {
        guard let model = verifiedModel else { return }
        #if DEBUG
        if let acknowledge = Self.debugLibraryAcknowledger {
            Task { await acknowledge(model.show.id, model.show.title, publication) }
            return
        }
        #endif
        Task { await LibraryDocumentStore.shared.acknowledgeShowPublication(model.show.id, title: model.show.title, publication: publication) }
    }

    // MARK: - Save a Copy Elsewhere… (ST-16, T28) and the failed-save close sheet (T23 D7)

    struct CopyElsewhereRequest {
        let originalFolder: String
        let completion: ((Bool) -> Void)?
    }

    /// Opens the native save panel named "<Show> copy" and saves the show there as a new, separate show (new show
    /// ID, titled after the chosen name), like Save As: the window then edits the copy. The original file and its
    /// last saved version are untouched. `completion` gets whether the copy was saved.
    ///
    /// M1 gate (T23 D7, T28): not AppKit's Save As (`runModalSavePanel`). With autosave in place, that first autosaves
    /// the original where it is; while that folder can't be reached it fails, presents "could not be autosaved" and
    /// abandons the copy, and when the folder is reachable it would change the original. The panel is ours; the save
    /// is NSDocument's own Save As publication (`save(to:ofType:for:)`), with the same verification.
    func saveACopyElsewhere(completion: ((Bool) -> Void)? = nil) {
        guard copyElsewhere == nil else { completion?(false); return }
        let request = CopyElsewhereRequest(originalFolder: fileURL?.deletingLastPathComponent().lastPathComponent ?? "", completion: completion)
        copyElsewhere = request
        // The original keeps its last saved version while the copy is chosen and saved: no automatic save of it.
        copyRetryGate.begin(retryPending: saveRetry != nil)
        cancelSaveRetry()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.copyName(for: showFileName)
        if let type = fileType.flatMap({ UTType($0) }) { panel.allowedContentTypes = [type] }
        panel.directoryURL = fileURL?.deletingLastPathComponent()
        panel.canCreateDirectories = true
        let window = windowForSheet
        let chosen: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            MainActor.assumeIsolated { self?.saveChosenCopy(request, chosen: response == .OK ? panel.url : nil, window: window) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: chosen) } else { chosen(panel.runModal()) }
    }

    private func saveChosenCopy(_ request: CopyElsewhereRequest, chosen url: URL?, window: NSWindow?) {
        guard let url, let typeName = fileType else {
            copyElsewhere = nil
            endCopyFlow(copySaved: false)
            request.completion?(false)
            return
        }
        save(to: url, ofType: typeName, for: .saveAsOperation) { [weak self] error in
            guard let self else { return request.completion?(false) ?? () }
            self.copyElsewhere = nil
            self.endCopyFlow(copySaved: error == nil)
            if let error, !((error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == NSUserCancelledError) {
                if let window {
                    self.presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
                } else {
                    _ = self.presentError(error)
                }
            }
            request.completion?(error == nil)
        }
    }

    /// Re-arms a retry suspended by the copy flow (canceled or failed copy), after a fresh interval.
    private func endCopyFlow(copySaved: Bool) {
        if copyRetryGate.end(copySaved: copySaved), gate.isEnabled, isDocumentEdited { scheduleSaveRetry() }
    }

    /// The show's name as in its file name, without the extension. `displayName` includes ".wwshow" when the Mac
    /// shows all file extensions, which must not leak into "<Show> copy" or the close sheet's wording.
    var showFileName: String { fileURL?.deletingPathExtension().lastPathComponent ?? displayName }

    private func saveCopy(_ request: CopyElsewhereRequest, to url: URL, ofType typeName: String, completionHandler: @escaping (Error?) -> Void) {
        let name = url.deletingPathExtension().lastPathComponent
        let copyHeader: ShowCatalogHeader
        do {
            copyHeader = ShowCatalogHeader(try store.header.operationModel(episodes: []).duplicatedAsNewShow().renamingShow(to: name))
        } catch { completionHandler(error); return }
        let copy = ShowCatalogRevision(header: copyHeader, episodes: store.captureRevision().episodes)
        let originalKey = documentKey
        // Adopting a new logical identity replaces the model and Undo history. Keep that exceptional
        // operation blocking; ordinary saves never replace live edits with their captured model.
        let snapshot = prepareSaveSnapshot(state: copy, revision: 1, to: url, operation: .saveAsOperation,
                                           allowsInteraction: false)
        status.set(.saving)
        super.save(to: url, ofType: typeName, for: .saveAsOperation) { [weak self] error in
            guard let self else { return completionHandler(error) }
            if error == nil, snapshot.result.withLock({ $0.receipt != nil }) {
                // The window now edits the copy: a new show, so the original's undo history and edit checkpoints
                // (whose changes the copy now holds) don't carry over.
                self.store.replacePublishedRevision(copy)
                self.undoManager?.removeAllActions()
                self.discardEditCheckpointsInBackground(for: originalKey, scope: snapshot.checkpointScope)
                self.status.setCopyNotice(Self.copyMessage(copyName: name, folder: url.deletingLastPathComponent().lastPathComponent,
                                                           originalFolder: request.originalFolder))
            }
            self.finishSave(saveOperation: .saveAsOperation, adopts: true, error: error, snapshot: snapshot,
                            candidateRevision: copy, restoredAtSaveStart: [])
            completionHandler(error)
        }
    }

    override func canClose(withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        if exportInterface.isRunning {
            exportInterface.explainCloseBlock()
            Self.reply(to: delegate, selector: shouldCloseSelector, document: self, shouldClose: false, contextInfo: contextInfo)
            return
        }
        if mixerTransactions.needsBarrier {
            Task { @MainActor in
                do {
                    try await mixerTransactions.barrier {
                        self.canCloseCaptured(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
                    }
                } catch {
                    Self.reply(to: delegate, selector: shouldCloseSelector, document: self,
                               shouldClose: false, contextInfo: contextInfo)
                    presentError(error)
                }
            }
            return
        }
        canCloseCaptured(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
    }

    private func canCloseCaptured(withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?,
                                  contextInfo: UnsafeMutableRawPointer?) {
        if exportInterface.isRunning {
            exportInterface.explainCloseBlock()
            Self.reply(to: delegate, selector: shouldCloseSelector, document: self, shouldClose: false, contextInfo: contextInfo)
            return
        }
        // T23 D7–D9: closing while the last save failed asks how to keep the changes (never AppKit's plain review,
        // and never closes silently). Every other state keeps AppKit's behavior.
        guard isDocumentEdited, let window = windowForSheet, let sheet = failedSaveCloseSheet() else {
            super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
            return
        }
        let reply = { (shouldClose: Bool) in
            Self.reply(to: delegate, selector: shouldCloseSelector, document: self, shouldClose: shouldClose, contextInfo: contextInfo)
        }
        presentFailedSaveCloseSheet(sheet, in: window) { [weak self] choice in
            switch choice {
            case .saveACopyElsewhere: self?.saveACopyElsewhere(completion: reply)
            case .dontSave: reply(true)
            default: reply(false)
            }
        }
    }

    /// Calls AppKit's `document:shouldClose:contextInfo:` callback.
    private static func reply(to delegate: Any, selector: Selector?, document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) {
        guard let selector, let object = delegate as? NSObject, object.responds(to: selector) else { return }
        typealias Callback = @convention(c) (NSObject, Selector, NSDocument, ObjCBool, UnsafeMutableRawPointer?) -> Void
        unsafeBitCast(object.method(for: selector), to: Callback.self)(object, selector, document, ObjCBool(shouldClose), contextInfo)
    }

    // MARK: - Automatic retry after a failed save (ST-11)

    #if DEBUG
    override func updateChangeCount(withToken changeCountToken: Any, for saveOperation: NSDocument.SaveOperationType) {
        super.updateChangeCount(withToken: changeCountToken, for: saveOperation)
        traceEditedState("updateChangeCount(withToken:) op \(saveOperation.rawValue)")
    }

    /// UI-test evidence only (F-OFFLINE seam): the edited state at each save-completion step.
    private func traceEditedState(_ step: String) {
        (Self.debugPublicationHooks as? UITestOfflineHooks)?.note("\(step): edited \(hasUnsavedModelChanges)")
    }
    #endif

    private func scheduleSaveRetry() {
        guard saveRetry == nil else { return }
        // During Save a Copy Elsewhere… the retry waits for the copy flow to end (re-armed then, after a fresh interval).
        guard copyRetryGate.allowsAutomaticSave else { copyRetryGate.suspendRetry(); return }
        status.setRetryingAutomatically(true)
        let retry = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.performSaveRetry() }
        }
        saveRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveRetryInterval, execute: retry)
    }

    private func cancelSaveRetry() {
        saveRetry?.cancel()
        saveRetry = nil
        status.setRetryingAutomatically(false)
    }

    private func performSaveRetry() {
        saveRetry = nil
        status.setRetryingAutomatically(false)
        guard copyRetryGate.allowsAutomaticSave else { copyRetryGate.suspendRetry(); return }
        guard gate.isEnabled, isDocumentEdited, fileURL != nil else { return }
        // D5: if the uncertain publication did land, adopt it rather than republishing against the old base (which
        // would fail the base check and report a false conflict).
        if case .acknowledgmentUncertain = status.saveStatus.state, adoptUncertainPublication() { return }
        autosave(withImplicitCancellability: false) { _ in }
    }

    /// Adopts the uncertain candidate when exactly its bytes are on disk and decode as a valid show: this document's
    /// on-disk base, publication and modification date become that revision. Returns `false` (nothing changed)
    /// otherwise; the caller then saves normally, and the base check stays honest.
    private func adoptUncertainPublication() -> Bool {
        guard let candidate = uncertainCandidate, let url = fileURL, let data = try? LocalFileOperations().read(url), data == candidate else { return false }
        let opener = DocumentOpener(coder: coder, coordination: AlreadyCoordinated(), recovery: recovery)
        guard case let .editable(document, fingerprint) = opener.outcome(for: data, url: url) else { return false }
        let captured = uncertainRevision
        let checkpointScope = self.checkpointScope
        uncertainCandidate = nil
        uncertainRevision = nil
        publication = document.publication
        onDiskBase = fingerprint
        nativeSaveBaseURL = url.standardizedFileURL
        self.checkpointScope = EditCheckpointScope(location: url)
        adoptVerifiedCatalog(document.payload, captured: captured)
        if let captured { store.adoptArchives(document.payload, captured: captured) }
        AlignmentRuntimeProvider.reconcileActive(for: self)
        fileModificationDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if store.catalogIdentity == captured?.identity {
            updateChangeCount(.changeCleared)
            scheduler?.cancelPending()
            discardEditCheckpointsInBackground(for: documentKey, scope: checkpointScope)
            status.set(.saved(revision: document.revision, at: Date()))
        } else {
            // Edits made since that save are still unsaved: publish them normally against the adopted base.
            status.set(.edited(autosaveEnabled: gate.isEnabled))
            scheduler?.reschedulePending()
        }
        acknowledgeToLibrary(document.publication)
        return true
    }

    override func writeSafely(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType) throws {
        guard let snapshot = writingSnapshot.withLock({ $0 }) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedFailureReasonErrorKey: "A captured document snapshot is required before writing."
            ])
        }
        // AppKit otherwise waits for its default file-wrapper creation, after our expensive work.
        if snapshot.allowsInteraction { unblockUserInteraction() }
        try ShowPersistenceLane.perform {
            let coder = ShowCatalogCoder()
            do {
                snapshot.beforeEncoding?()
                let catalog = try snapshot.draft.resolved()
                let candidate = try coder.encodeDocument(catalog, revision: snapshot.revision,
                                                         publicationID: snapshot.publicationID)
                snapshot.result.withLock { $0.candidate = candidate; $0.catalog = catalog }
                let publisher = DocumentPublisher(coder: coder, coordination: AlreadyCoordinated(),
                                                  recovery: snapshot.recovery, hooks: snapshot.hooks)
                let receipt = try publisher.publish(
                    encoded: candidate, key: snapshot.key, to: url, target: snapshot.target,
                    retainPrior: snapshot.retainPrior, isCanceled: { false },
                    step: .external { _, _ in
                        try super.writeSafely(to: url, ofType: typeName, for: saveOperation)
                    },
                    followUp: .none)
                let scope = Self.adoptsPublication(saveOperation) ? EditCheckpointScope(location: url) : nil
                snapshot.result.withLock { $0.receipt = receipt; $0.checkpointScope = scope }
            } catch {
                if let candidate = snapshot.result.withLock({ $0.candidate }),
                   (try? LocalFileOperations().read(url)) == candidate.data {
                    snapshot.result.withLock { $0.candidateIsOnDisk = true }
                }
                throw error
            }
        }
    }

    // MARK: - Autosave policy (C6)

    override func scheduleAutosaving() {
        // Documented customization point. OFF: nothing is scheduled and the document stays dirty.
        guard gate.isEnabled else {
            if hasUnsavedModelChanges { status.set(.edited(autosaveEnabled: false)) }
            return
        }
        scheduler?.noteEdit()
    }

    override func autosave(withImplicitCancellability autosavingIsImplicitlyCancellable: Bool, completionHandler: @escaping (Error?) -> Void) {
        autosave(withImplicitCancellability: autosavingIsImplicitlyCancellable, captureNativeState: true,
                 completionHandler: completionHandler)
    }

    private func autosave(
        withImplicitCancellability autosavingIsImplicitlyCancellable: Bool, captureNativeState: Bool,
        completionHandler: @escaping (Error?) -> Void
    ) {
        // Every automatic entry (our scheduler, window/app deactivation, Close/Quit while ON) re-checks the flag.
        guard gate.isEnabled else {
            noteAutosaveSkipped()
            completionHandler(CocoaError(.userCancelled))
            return
        }
        // While Save a Copy Elsewhere… runs, the original keeps its last saved version (an honest cancellation).
        guard copyRetryGate.allowsAutomaticSave else {
            completionHandler(CocoaError(.userCancelled))
            return
        }
        // ST-11: while a retry after a failed save is pending, other automatic attempts wait for it (it saves the
        // latest edits). Close/Quit autosaves (not implicitly cancellable) still go ahead.
        if saveRetry != nil, autosavingIsImplicitlyCancellable {
            completionHandler(CocoaError(.userCancelled))
            return
        }
        if autosavingIsImplicitlyCancellable,
           !saveRequests.isEmpty || preparedAutosaves > 0 || mixerTransactions.isBusy {
            scheduler?.reschedulePending()
            completionHandler(CocoaError(.userCancelled))
            return
        }
        if captureNativeState && mixerTransactions.needsBarrier {
            Task { @MainActor in
                do {
                    try await mixerTransactions.captureForSave()
                    autosave(withImplicitCancellability: autosavingIsImplicitlyCancellable, captureNativeState: false,
                             completionHandler: completionHandler)
                } catch { completionHandler(error) }
            }
        } else {
            autosaveCaptured(withImplicitCancellability: autosavingIsImplicitlyCancellable, completionHandler: completionHandler)
        }
    }

    private func autosaveCaptured(
        withImplicitCancellability implicitlyCancellable: Bool, completionHandler: @escaping (Error?) -> Void
    ) {
        // AppKit's autosave holds file access while calling save(to:); capture before entering that context.
        preparedAutosaves += 1
        super.autosave(withImplicitCancellability: implicitlyCancellable) { [self] error in
            preparedAutosaves -= 1
            completionHandler(error)
        }
    }

    override func updateChangeCount(_ change: NSDocument.ChangeType) {
        if change == .changeCleared, let saved = saveChangeCount, Self.adoptsPublication(saved.operation),
           let snapshot = writingSnapshot.withLock({ $0 }),
           snapshot.result.withLock({ $0.receipt != nil }), snapshot.identity != store.catalogIdentity {
            // With autosave off, AppKit clears all changes instead of using its asynchronous-save token.
            // Account for only the captured edits, preserving later Undo/Redo steps and their dirty state.
            saveChangeCount = nil
            super.updateChangeCount(withToken: saved.token, for: saved.operation)
        } else {
            super.updateChangeCount(change)
        }
        if change == .changeReadOtherContents, fileURL == nil {
            // AppKit read from its temporary autosave location; that file is not the untitled show's base.
            nativeSaveBaseURL = nil
            onDiskBase = nil
            checkpointScope = .untitled
            setAsideEditCheckpoints(scope: .untitled)
        }
        #if DEBUG
        if change == .changeDone || change == .changeUndone || change == .changeRedone { traceEditedState("updateChangeCount \(change.rawValue)") }
        #endif
        // ST-11: a visible save failure stays until the next attempt resolves it (no flicker back to "Edited").
        if hasUnsavedModelChanges, saveRetry == nil { status.set(.edited(autosaveEnabled: gate.isEnabled)) }
    }

    func autosavePolicyDidChange(wasEnabled: Bool) {
        if !gate.isEnabled {
            cancelSaveRetry()
            scheduler?.cancelPending()
            if hasUnsavedModelChanges { status.set(.edited(autosaveEnabled: false)) }
        } else if !wasEnabled, hasUnsavedModelChanges {
            // OFF → ON with pending edits: publish them.
            status.set(.edited(autosaveEnabled: true))
            scheduler?.reschedulePending()
        }
    }

    /// A coalesced edit changed the model without a new undo step (and so without `updateChangeCount`): restart
    /// quiescence so the next edit checkpoint or autosave contains the whole burst.
    func coalescedEditDidChangeModel() {
        guard hasUnsavedModelChanges else { return }
        scheduleAutosaving()
    }

    private func performQuiescentWork(_ work: QuiescentWork) {
        switch work {
        case .publish:
            guard hasUnsavedModelChanges || presentedFileURL == nil else { return }
            autosave(withImplicitCancellability: true) { _ in }
        case .editCheckpoint:
            writeEditCheckpoint()
        }
    }

    private func noteAutosaveSkipped() {
        if hasUnsavedModelChanges { status.set(.autosaveSkipped) }
    }

    // MARK: - C2b edit checkpoints

    private func setAsideEditCheckpoints(scope: EditCheckpointScope) {
        let recovery = recovery, key = documentKey
        ShowPersistenceLane.enqueue { [weak self] in
            do {
                try recovery.setAsideEditCheckpoints(for: key, scope: scope)
                // Old records have no owner. Preserve them as separate-copy offers, never as active edits.
                try recovery.setAsideEditCheckpoints(for: key)
            } catch {
                Task { @MainActor [weak self] in self?.presentError(error) }
            }
        }
    }

    private func writeEditCheckpoint() {
        guard gate.isEnabled, hasUnsavedModelChanges, !persistenceClosed else { return }
        guard !checkpointInFlight, writingSnapshot.withLock({ $0 == nil }) else {
            scheduler?.reschedulePending()
            return
        }
        checkpointInFlight = true
        let draft = store.captureCatalog(), generation = store.modelGeneration
        let revision = revision + 1, base = onDiskBase, key = documentKey, scope = checkpointScope, recovery = recovery, gate = gate
        var beforeEncoding: (@Sendable () -> Void)?
        #if DEBUG
        beforeEncoding = Self.debugBeforeCheckpointEncoding
        #endif
        let checkpointHook = beforeEncoding
        ShowPersistenceLane.enqueue { [weak self] in
            let result = Result {
                guard gate.isEnabled else { return nil as Date? }
                checkpointHook?()
                let coder = ShowCatalogCoder()
                let snapshot = try coder.encode(draft.resolved(), revision: revision)
                return try recovery.writeEditCheckpoint(
                    snapshot: snapshot, base: base, schemaVersion: coder.format.currentSchemaVersion, for: key, scope: scope
                ).createdAt
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.checkpointInFlight = false
                guard !self.persistenceClosed else { return }
                switch result {
                case let .success(date):
                    guard self.store.modelGeneration == generation, self.onDiskBase == base, self.checkpointScope == scope,
                          self.gate.isEnabled, self.hasUnsavedModelChanges,
                          !self.status.saveStatus.state.isAutomaticallyRetryable, let date else { return }
                    self.status.set(.recoveryCheckpoint(at: date))
                case let .failure(error):
                    self.presentError(error)
                }
            }
        }
    }

    private func discardEditCheckpointsInBackground(for key: DocumentKey, scope: EditCheckpointScope) {
        let recovery = recovery
        ShowPersistenceLane.enqueue { [weak self] in
            do { try recovery.discardEditCheckpoints(for: key, scope: scope) }
            catch { Task { @MainActor [weak self] in self?.presentError(error) } }
        }
    }

    private func discardOfferedCheckpointsInBackground(_ urls: [URL], for key: DocumentKey) {
        let recovery = recovery
        ShowPersistenceLane.enqueue { [weak self] in
            do { try recovery.discardOfferedEditCheckpoints(urls, for: key) }
            catch { Task { @MainActor [weak self] in self?.presentError(error) } }
        }
    }

    private func refreshEditCheckpointOfferInBackground() {
        let recovery = recovery, key = documentKey, base = onDiskBase, scope = checkpointScope
        let excluded = restoredOfferURLs.union(setAsideOfferURLs)
        ShowPersistenceLane.enqueue { [weak self] in
            let offer = EditCheckpointOffer.assess(
                recovery.offeredEditCheckpoints(for: key, scope: scope), documentID: key.rawValue, onDisk: base,
                coder: ShowPackageCoder(),
                belongsToDocument: { .show($0.show.id) == key }
            ).excluding(excluded)
            Task { @MainActor [weak self] in
                guard let self, !self.persistenceClosed, self.documentKey == key, self.onDiskBase == base, self.checkpointScope == scope,
                      self.restoredOfferURLs.union(self.setAsideOfferURLs) == excluded else { return }
                self.status.setEditCheckpointOffer(offer.isEmpty ? nil : offer)
            }
        }
    }

    // MARK: - C2b recovery offer (#84)

    /// Re-reads the offered records and re-checks each against the publication on disk now.
    func refreshEditCheckpointOffer() {
        let showID = store.residentModel.show.id
        let offer = EditCheckpointOffer.assess(
            recovery.offeredEditCheckpoints(for: documentKey, scope: checkpointScope),
            documentID: documentKey.rawValue, onDisk: onDiskBase, coder: ShowPackageCoder(),
            belongsToDocument: { $0.show.id == showID }
        ).excluding(restoredOfferURLs.union(setAsideOfferURLs))
        status.setEditCheckpointOffer(offer.isEmpty ? nil : offer)
    }

    /// "Restore Unsaved Changes": only while the record is based on exactly the publication on disk. Applies the
    /// whole snapshot as one undoable edit; the document is dirty and is never marked saved by a restore.
    func restoreOfferedEditCheckpoint() {
        refreshEditCheckpointOffer()
        guard let offer = status.editCheckpointOffer, let candidate = offer.candidate,
              offer.candidateMode(restoreInEffect: isEditCheckpointRestoreInEffect) == .restore else { return }
        // One undo step: the model change (which marks the document dirty) and the "restored" mark, so Undo of the
        // restore also un-marks the record and offers it again; Redo marks it again.
        let undo = undoManager
        undo?.beginUndoGrouping()
        defer { undo?.endUndoGrouping() }
        guard store.applyCompleteReplacement("Restore Unsaved Changes", model: candidate.payload) else { return }
        markRestored(candidate.url)
        undo?.setActionName("Restore Unsaved Changes")
    }

    private func markRestored(_ url: URL) {
        restoredOfferURLs.insert(url)
        undoManager?.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated { document.unmarkRestored(url) }
        }
        refreshEditCheckpointOffer()
    }

    private func unmarkRestored(_ url: URL) {
        restoredOfferURLs.remove(url)
        undoManager?.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated { document.markRestored(url) }
        }
        refreshEditCheckpointOffer()
    }

    /// "Open as Separate Copy": a new untitled show (new show ID, so it can't be mistaken for this one), dirty
    /// and unsaved. Never merged into this show and never published by itself. The records stay until the copy
    /// is saved; if the copy is closed without saving, the offer returns here.
    func openOfferedEditCheckpointAsCopy() {
        guard let offer = status.editCheckpointOffer, let candidate = offer.candidate else { return }
        let urls: Set<URL> = [candidate.url]
        let copy = ShowDocument.openUntitledCopy(of: candidate.payload.duplicatedAsNewShow())
        copy.resolvesOffer = OfferResolution(key: documentKey, urls: Array(urls), source: self)
        setAsideOfferURLs.formUnion(urls)
        refreshEditCheckpointOffer()
    }

    /// Discard (after the user confirmed): deletes exactly the record shown. Other records (for example from
    /// another crashed session) and problem reports stay and are offered next.
    func discardOfferedEditCheckpoint() {
        guard let candidate = status.editCheckpointOffer?.candidate else { return }
        let recovery = recovery, key = documentKey
        ShowPersistenceLane.enqueue { [weak self] in
            let result = Result { try recovery.discardOfferedEditCheckpoints([candidate.url], for: key) }
            Task { @MainActor [weak self] in
                guard let self, !self.persistenceClosed, self.documentKey == key else { return }
                if case let .failure(error) = result { self.presentError(error) }
                self.refreshEditCheckpointOfferInBackground()
            }
        }
    }

    /// Hides the "couldn't be restored" report in this window (after confirmation). Nothing is deleted.
    func hideEditCheckpointProblems() {
        guard let offer = status.editCheckpointOffer else { return }
        setAsideOfferURLs.formUnion(offer.problems.map(\.url))
        refreshEditCheckpointOffer()
    }

    /// A restored record is in effect (until it's saved, undone or discarded with Don't Save).
    var isEditCheckpointRestoreInEffect: Bool { !restoredOfferURLs.isEmpty }

    var editCheckpointProblemURLs: [URL] { status.editCheckpointOffer?.problems.map(\.url) ?? [] }

    /// After a verified publication of this document. A restored record is deleted only when the publication
    /// contains its restore: the restore was in effect when the save started and still is, and the published
    /// candidate equals the current model (no undo or edits in between). Otherwise it stays for a later save.
    private func resolveOfferRecordsAfterVerifiedSave(restoredAtSaveStart: Set<URL>, publishedEqualsCurrent: Bool) {
        let contained = RestoredEditCheckpoints.resolved(byPublicationStartedWith: restoredAtSaveStart, restoredNow: restoredOfferURLs,
                                                         publishedEqualsCurrent: publishedEqualsCurrent)
        if !contained.isEmpty {
            discardOfferedCheckpointsInBackground(Array(contained), for: documentKey)
            restoredOfferURLs.subtract(contained)
        }
        if let resolution = resolvesOffer {
            resolvesOffer = nil
            discardOfferedCheckpointsInBackground(resolution.urls, for: resolution.key)
            resolution.source?.offerCopyWasSaved(Set(resolution.urls))
        }
        // A restore offer becomes "based on an older revision" once a newer version is saved.
        refreshEditCheckpointOfferInBackground()
    }

    fileprivate func offerCopyWasSaved(_ urls: Set<URL>) {
        setAsideOfferURLs.subtract(urls)
        refreshEditCheckpointOfferInBackground()
    }

    fileprivate func offerCopyClosedUnsaved(_ urls: Set<URL>) {
        setAsideOfferURLs.subtract(urls)
        refreshEditCheckpointOffer()
    }

    struct OfferResolution {
        let key: DocumentKey
        let urls: [URL]
        weak var source: ShowDocument?
    }

    override func close() {
        guard !exportInterface.isRunning else { exportInterface.explainCloseBlock(); return }
        exportInterface.dismiss()
        guard !mixerTransactions.isClosed else { return }
        if mixerTransactions.needsBarrier {
            Task { @MainActor in
                do { try await mixerTransactions.barrier(replacingInstances: true) { self.closeCaptured() } }
                catch { presentError(error) }
            }
            return
        }
        closeCaptured()
    }

    private func closeCaptured() {
        guard !exportInterface.isRunning else { exportInterface.explainCloseBlock(); return }
        exportInterface.dismiss()
        let discard = isDocumentEdited
        let recovery = recovery, key = documentKey, scope = checkpointScope, restored = Array(restoredOfferURLs)
        persistenceClosed = true
        do {
            // Close must finish queued recovery work before termination can leave it behind.
            try ShowPersistenceLane.finishRecovery {
                if discard {
                    try recovery.discardEditCheckpoints(for: key, scope: scope)
                    if !restored.isEmpty {
                        try recovery.discardOfferedEditCheckpoints(restored, for: key)
                    }
                }
            }
        } catch {
            persistenceClosed = false
            presentError(error)
            return
        }
        mixerTransactions.finishClosingAfterCapture()
        store.closeResidency()
        verifiedEpisodes = [:]
        for state in ShowWindowRegistry.states(for: store) {
            state.mixerPresentation.originDidClose()
            state.reviewPresentation.originDidClose()
        }
        EpisodeWorkspaceViewStore.flushPending()
        if let resolution = resolvesOffer {
            // A copy closed without saving: the records stay, and the original show offers them again.
            resolvesOffer = nil
            resolution.source?.offerCopyClosedUnsaved(Set(resolution.urls))
        }
        scheduler?.cancelPending()
        cancelSaveRetry()
        LibraryWindowController.documentDidClose(self)
        super.close()
        libraryController = nil
    }

    // MARK: - Provider versions (evidence only)

    override func presentedItemDidGain(_ version: NSFileVersion) {
        super.presentedItemDidGain(version)
        refreshProviderConflictsSoon()
    }

    override func presentedItemDidResolveConflict(_ version: NSFileVersion) {
        super.presentedItemDidResolveConflict(version)
        refreshProviderConflictsSoon()
    }

    private var afterFirstFrameScheduled = false

    /// Runs the deferred open work after a window of this document first appears, on every display path:
    /// `showWindows()`, a window attached by state restoration (which never calls `showWindows()`;
    /// `windowDidAttach()` from the show window), or, on a revert while a window is visible, the next turn.
    /// A document that is never displayed presents neither the offer nor provider versions; its deferred work
    /// runs as soon as one of its windows appears.
    private func scheduleAfterFirstFrame() {
        afterFirstFrameScheduled = true
        if windowControllers.contains(where: { $0.window?.isVisible == true }) {
            DispatchQueue.main.async { [weak self] in self?.runAfterFirstFrame() }
        }
    }

    override func showWindows() {
        let firstShow = !windowControllers.contains { $0.window?.isVisible == true }
        let interval = firstShow ? OpenSignposts.begin("window.firstCommit") : nil
        super.showWindows()
        if firstShow { OpenSignposts.endAfterCommit(interval) }
        scheduleDeferredWorkAfterFrame()
        // #159: a D14 sheet that is still pending (it couldn't appear on an earlier display) is asked on the next turn,
        // once the window is on screen, whatever the deferred work above has already done.
        DispatchQueue.main.async { [weak self] in self?.presentFormatUpdatePromptIfNeeded() }
    }

    /// Called by the show window when it is attached, on every display path (including state restoration).
    func windowDidAttach() {
        scheduleDeferredWorkAfterFrame()
    }

    private func scheduleDeferredWorkAfterFrame() {
        guard afterFirstFrameScheduled else { return }
        OpenSignposts.afterFirstFrame { [weak self] in self?.runAfterFirstFrame() }
    }

    private func runAfterFirstFrame() {
        guard afterFirstFrameScheduled else { return }
        afterFirstFrameScheduled = false
        OpenSignposts.measure("document.deferred") {
            if let url = fileURL { status.setProviderConflicts(ProviderConflictReport.inspect(url)) }
            if !isAwaitingFormatUpdate { refreshEditCheckpointOfferInBackground() }
        }
        presentFormatUpdatePromptIfNeeded()
    }

    // MARK: - Format update (#159, C5)

    private func formatUpdateSaveRefusal() -> CocoaError {
        CocoaError(.fileWriteNoPermission, userInfo: [
            NSLocalizedDescriptionKey: "“\(showFileName)” needs to be updated to the current format before it can be saved.",
            NSLocalizedRecoverySuggestionErrorKey: "Close and reopen the show, then choose Update. The original file wasn't changed.",
        ])
    }

    /// Update (D14) and Try Again (D15): runs the C5 migration off the main thread (backup → stage → validate → C3
    /// publication, coordinated on behalf of this document), then reads the file back independently and decides from
    /// what is on disk: a valid update of this show is adopted; exactly the original bytes mean D15; anything else is
    /// reported without claiming the original is unchanged.
    func updateFormat() {
        guard FormatUpdatePolicy.allowsUpdateAttempt(status.formatUpdate), let url = fileURL, let original = formatUpdateOriginal else { return }
        status.setFormatUpdate(.updating)
        let key = documentKey
        var hooks: any PublicationHooks = NoPublicationHooks()
        #if DEBUG
        if let debugHooks = Self.debugFormatUpdateHooks { hooks = debugHooks }
        #endif
        let coordination = PresenterFileCoordination(presenter: self)
        let migrator = DocumentMigrator.show(publisher: DocumentPublisher(coder: coder, coordination: coordination, recovery: recovery, hooks: hooks))
        // The activity keeps NSDocument's own saves, reverts and closes behind the update; the block's thread isn't
        // documented, so it hops to the main actor explicitly.
        performActivity(withSynchronousWaiting: false) { [weak self] finishActivity in
            let finish = ActivityCompletion(finishActivity)
            Task { @MainActor in
                let attempt = await Task.detached(priority: .userInitiated) {
                    let errorDetail: String?
                    do {
                        _ = try migrator.migrate(url, key: key, expectedOriginal: original)
                        errorDetail = nil
                    } catch {
                        errorDetail = Self.formatUpdateDetail(error)
                    }
                    let onDisk = try? coordination.coordinateReading(at: url) { try LocalFileOperations().read($0) }
                    return (errorDetail: errorDetail, onDisk: onDisk)
                }.value
                self?.finishFormatUpdate(errorDetail: attempt.errorDetail, original: original, onDisk: attempt.onDisk, url: url)
                finish.run()
            }
        }
    }

    /// NSDocument's activity completion handler, carried to the main actor (it may be called from any thread).
    private struct ActivityCompletion: @unchecked Sendable {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }

    private nonisolated static func formatUpdateDetail(_ error: any Error) -> String {
        if case let .invalidCandidate(reason) = error as? PublicationError, let description = reason.errorDescription {
            return description
        }
        if error is PublicationError { return error.localizedDescription }
        return (error as NSError).localizedFailureReason ?? error.localizedDescription
    }

    private func finishFormatUpdate(errorDetail: String?, original: Data, onDisk: Data?, url: URL) {
        guard status.formatUpdate == .updating else { return }
        guard fileURL?.standardizedFileURL == url.standardizedFileURL else {
            // The show was moved or renamed during the update: what's at its new location wasn't checked here.
            formatUpdateOriginal = nil
            status.setFormatUpdate(.interrupted(reason: "its file was moved while WaveWrangler was updating it. Close and reopen it to see what's there now"))
            return
        }
        let opener = DocumentOpener(coder: coder, coordination: AlreadyCoordinated(), recovery: recovery, identityOf: { .show($0.header.show.id) })
        var adopted: (document: DecodedDocument<ShowCatalog>, fingerprint: RevisionFingerprint)?
        if let onDisk, ShowPackage.isSnapshot(onDisk),
           case let .editable(document, fingerprint) = opener.outcome(for: onDisk, url: url, key: documentKey) {
            adopted = (document, fingerprint)
        }
        switch FormatUpdateOutcome.classify(errorDetail: errorDetail, original: original, onDiskNow: onDisk,
                                            onDiskIsCurrentFormatOfThisShow: adopted != nil) {
        case .updated:
            guard let adopted else { return }
            store.replaceLoadedCatalog(adopted.document.payload)
            adoptVerifiedCatalog(adopted.document.payload)
            publication = adopted.document.publication
            onDiskBase = adopted.fingerprint
            nativeSaveBaseURL = url.standardizedFileURL
            checkpointScope = EditCheckpointScope(location: url)
            fileType = DocumentTypes.show
            fileModificationDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            formatUpdateOriginal = nil
            status.setFormatUpdate(nil)
            status.set(.saved(revision: adopted.document.revision, at: Date()))
            setAsideEditCheckpoints(scope: checkpointScope)
            refreshEditCheckpointOfferInBackground()
            acknowledgeToLibrary(adopted.document.publication)
        case let .unchanged(detail):
            status.setFormatUpdate(.failed(detail: detail))
        case .changedElsewhere:
            formatUpdateOriginal = nil
            status.setFormatUpdate(.interrupted(
                reason: "its file was changed by something else while WaveWrangler was updating it. Close and reopen it to see what's there now"
            ))
        }
    }

    private nonisolated func refreshProviderConflictsSoon() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let url = self.fileURL else { return }
                self.status.setProviderConflicts(ProviderConflictReport.inspect(url))
            }
        }
    }

    // MARK: - Copies

    /// Opens `model` in a new untitled, dirty document (used for recovered checkpoints and edit-checkpoint
    /// copies). It can only be kept by saving it as a new document; nothing existing is overwritten.
    @discardableResult
    static func openUntitledCopy(of model: ShowDocumentModel) -> ShowDocument {
        let document = ShowDocument()
        document.store.replaceLoadedModel(model)
        document.updateChangeCount(.changeDone)
        NSDocumentController.shared.addDocument(document)
        document.makeWindowControllers()
        document.showWindows()
        return document
    }

    /// Duplicate (File ▸ Duplicate) creates a distinct show with a new `ShowID`, so the original and the
    /// copy can coexist in the library. Show-scoped IDs (episodes, sources, speakers…) are kept.
    override func duplicate(_ sender: Any?) {
        guard mixerTransactions.needsBarrier else { super.duplicate(sender); return }
        Task { @MainActor in
            do {
                try await mixerTransactions.barrier {
                    // This is the native commit-and-duplicate action, with editors suspended for capture.
                    self.performDuplicateAction()
                }
            } catch { presentError(error) }
        }
    }

    private func performDuplicateAction() { super.duplicate(nil) }

    override func duplicate() throws -> NSDocument {
        guard !isViewingForEditing, saveStatus.state.allowsDuplicateOrSaveAs else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard !mixerTransactions.needsBarrier || mixerTransactions.isInsideBarrier else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedFailureReasonErrorKey: "Audio Unit state must be captured before duplicating this show."
            ])
        }
        // AppKit's default duplicate writes a temporary file without our verified-save snapshot.
        let show = ShowDocument()
        show.fileType = DocumentTypes.show
        show.displayName = "\(showFileName) copy"
        show.store.replacePublishedRevision(store.captureRevision().duplicatedAsNewShow())
        show.updateChangeCount(.changeDone)
        NSDocumentController.shared.addDocument(show)
        NSFileCoordinator.addFilePresenter(show)
        show.makeWindowControllers()
        show.showWindows()
        return show
    }
}

/// Error for a damaged show file that offers whole validated checkpoints from this Mac as a new copy.
/// The damaged file is never modified.
enum DocumentRecoveryOffer {
    static func error(for error: PersistenceError, candidates: [RecoveryCandidate<ShowCatalog>]) -> NSError {
        let base = self.error(for: error, candidates: [RecoveryCandidate<ShowDocumentModel>]())
        guard let newest = candidates.first else { return base }
        do {
            let model = try newest.document.payload.materializedModel()
            var userInfo = base.userInfo
            userInfo[NSLocalizedRecoverySuggestionErrorKey] =
                "A complete earlier revision (\(newest.document.revision)) is kept on this Mac. You can open it as a new, unsaved copy. The damaged file is left unchanged."
            userInfo[NSLocalizedRecoveryOptionsErrorKey] = ["Open Recovered Copy", "Cancel"]
            userInfo[NSRecoveryAttempterErrorKey] = RecoveryAttempter(model: model)
            return NSError(domain: base.domain, code: base.code, userInfo: userInfo)
        } catch {
            var userInfo = base.userInfo
            userInfo[NSLocalizedRecoverySuggestionErrorKey] =
                "The earlier revision could not be fully validated: \(error.localizedDescription). The damaged file and recovery evidence remain unchanged."
            return NSError(domain: base.domain, code: base.code, userInfo: userInfo)
        }
    }

    static func error(for error: PersistenceError, candidates: [RecoveryCandidate<ShowDocumentModel>]) -> NSError {
        var userInfo: [String: Any] = [
            NSLocalizedDescriptionKey: error.errorDescription ?? "The document is damaged.",
            NSLocalizedFailureReasonErrorKey: error.failureReason ?? "",
        ]
        if let newest = candidates.first {
            userInfo[NSLocalizedRecoverySuggestionErrorKey] =
                "A complete earlier revision (\(newest.document.revision)) is kept on this Mac. You can open it as a new, unsaved copy. The damaged file is left unchanged."
            userInfo[NSLocalizedRecoveryOptionsErrorKey] = ["Open Recovered Copy", "Cancel"]
            userInfo[NSRecoveryAttempterErrorKey] = RecoveryAttempter(model: newest.document.payload)
        } else {
            userInfo[NSLocalizedRecoverySuggestionErrorKey] = error.recoverySuggestion ?? ""
        }
        return NSError(domain: "com.brandonmartinez.wavewrangler.persistence", code: 1, userInfo: userInfo)
    }

    /// NSErrorRecoveryAttempting: AppKit calls this on the main thread from error presentation.
    final class RecoveryAttempter: NSObject {
        let model: ShowDocumentModel

        init(model: ShowDocumentModel) {
            self.model = model
        }

        override func attemptRecovery(fromError error: Error, optionIndex recoveryOptionIndex: Int) -> Bool {
            guard recoveryOptionIndex == 0 else { return false }
            let model = model
            MainActor.assumeIsolated { _ = ShowDocument.openUntitledCopy(of: model) }
            return true
        }
    }
}
