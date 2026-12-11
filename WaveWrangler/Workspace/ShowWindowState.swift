import AppKit
import Observation
import SwiftUI
import WWCore
import WWOrganizer

/// Per-window state of a show window (IA-02: each window keeps its own selection, destination, sidebar
/// and inspector visibility; the document, undo history and save state are shared). Menu commands route
/// here through `CommandRouter`.
@MainActor
@Observable
final class ShowWindowState {
    enum SidebarSelection: Hashable {
        case episode(EpisodeID)
        case showInfo
    }

    var sidebarSelection: SidebarSelection? {
        didSet {
            guard oldValue != sidebarSelection else { return }
            reviewSelectionGeneration += 1
            invalidateBoundReview()
            updateEpisodePin()
            if reportsInteractions { Responsiveness.interaction("show.sidebarSelection") }
        }
    }
    var destination: ShowDestination = .setup {
        didSet {
            persistWorkspacePanels()
            if oldValue == .alignment, destination != .alignment, let alignmentModel,
               alignmentModel.listeningMode != .productionMix || !mixerPresentation.isDetached {
                alignmentModel.stopAudition()
            }
            // Leaving Review revokes pending handoffs even if a new Setup selects the same speaker.
            guard oldValue != destination, destination != .review else { return }
            reviewSelectionGeneration += 1
            invalidateBoundReview()
        }
    }
    var inspectorPresented = true { didSet { persistWorkspacePanels() } }
    var recordingsPresented: Bool {
        get { (bottomPanePresented && bottomPaneContent == .recordings) || workspaceIsDetached(.recordings) }
        set {
            if newValue { openWorkspace(.recordings) }
            else if bottomPaneContent == .recordings { bottomPanePresented = false }
        }
    }
    var exportPresented = false
    enum WorkspaceInspector: String, CaseIterable {
        case recording = "Recording"
        case alignment = "Alignment"
        case transcript = "Transcript & review"
        case episode = "Episode"

        var symbol: String {
            switch self {
            case .recording: "slider.horizontal.3"
            case .alignment: "waveform.path"
            case .transcript: "text.bubble"
            case .episode: "info.circle"
            }
        }

        var identifier: String {
            switch self {
            case .recording: "recording"
            case .alignment: "alignment"
            case .transcript: "transcript"
            case .episode: "episode"
            }
        }

        var title: String { self == .recording ? "Selection" : rawValue }
    }
    var workspaceInspector = WorkspaceInspector.recording { didSet { persistWorkspacePanels() } }

    var reviewPanelPresented: Bool {
        get { bottomPanePresented && bottomPaneContent == .review }
        set {
            if newValue { bottomPaneContent = .review }
            bottomPanePresented = newValue
        }
    }

    var bottomPanePresented: Bool {
        get { selectedEpisodeID.map { listeningState(for: $0).workspace.reviewPanelPresented } ?? false }
        set {
            if let episode = selectedEpisodeID { listeningState(for: episode).workspace.reviewPanelPresented = newValue }
        }
    }

    var bottomPaneContent: EpisodeBottomPaneContent {
        get { selectedEpisodeID.map { listeningState(for: $0).workspace.bottomPaneContent } ?? .review }
        set {
            if let episode = selectedEpisodeID { listeningState(for: episode).workspace.bottomPaneContent = newValue }
        }
    }

    @ObservationIgnored lazy var mixerPresentation = EpisodeMixerPresentation(state: self)
    @ObservationIgnored lazy var reviewPresentation = EpisodeReviewPresentation(state: self)
    @ObservationIgnored lazy var workbenchPresentation = EpisodeWorkbenchPresentation(state: self)
    var setupController: EpisodeSetupViewController?

    func workspaceIsDetached(_ content: EpisodeBottomPaneContent) -> Bool {
        switch content {
        case .review: reviewPresentation.isDetached
        case .mixer: mixerPresentation.isDetached
        case .recordings, .alignment: workbenchPresentation.isDetached(content)
        }
    }

    func openWorkspace(_ content: EpisodeBottomPaneContent, separateWindow: Bool? = nil) {
        guard selectedEpisodeID != nil else { return }
        let detached = separateWindow ?? AppSettings.shared.workspacesInSeparateWindows
        pendingSeparateWorkspace = nil
        select(.alignment)
        if detached && (content == .review || content == .mixer) && cleanupModel == nil {
            pendingSeparateWorkspace = content
            return
        }
        if detached || workspaceIsDetached(content) {
            detachWorkspace(content)
        } else {
            bottomPaneContent = content
            bottomPanePresented = true
        }
    }

    func toggleWorkspace(_ content: EpisodeBottomPaneContent, alternatePlacement: Bool = false) {
        pendingSeparateWorkspace = nil
        let separateWindow = AppSettings.shared.workspacesInSeparateWindows != alternatePlacement
        if alternatePlacement && !separateWindow && workspaceIsDetached(content) {
            reattachWorkspace(content)
        } else if separateWindow || workspaceIsDetached(content) {
            openWorkspace(content, separateWindow: true)
        } else if bottomPanePresented && bottomPaneContent == content {
            bottomPanePresented = false
        } else {
            openWorkspace(content, separateWindow: false)
        }
    }

    func detachWorkspace(_ content: EpisodeBottomPaneContent) {
        switch content {
        case .review: reviewPresentation.detach()
        case .mixer: mixerPresentation.detach()
        case .recordings, .alignment: workbenchPresentation.detach(content)
        }
    }

    func reattachWorkspace(_ content: EpisodeBottomPaneContent) {
        switch content {
        case .review: reviewPresentation.reattach()
        case .mixer: mixerPresentation.reattach()
        case .recordings, .alignment: workbenchPresentation.reattach(content)
        }
    }

    func toggleWorkspaceInspector(_ activity: WorkspaceInspector) {
        if inspectorPresented, workspaceInspector == activity {
            inspectorPresented = false
        } else {
            workspaceInspector = activity
            inspectorPresented = true
        }
    }

    var compactInspectorWidth: CGFloat { destination == .alignment ? 300 : 190 }
    var sidebarVisibility: NavigationSplitViewVisibility = .all
    var renamingEpisodeID: EpisodeID?
    /// Incremented to ask the episode inspector to focus its Title field (⌘I).
    var titleFocusRequest = 0
    var saveStatusPopoverShown = false
    var dismissedMessageBar: String?
    /// Set one main-queue turn after the window is attached. A message bar present at the window's very first
    /// layout (the C2b offer exists before the window does) broke the split view's layout; it appears after.
    var isWindowAttached = false
    /// The C2b offer heading already announced in this window (announced once, never moving focus).
    @ObservationIgnored private var announcedEditCheckpointHeading: String?
    /// Whether the Episodes list has keyboard focus (Edit › Delete / Move act on the focused list only).
    var episodeListFocused = false
    /// Set by File › Save so the following "Saved" is announced (states §7).
    @ObservationIgnored var explicitSavePending = false
    /// The Alignment workspace currently displayed in this window, for inspector and menu routing.
    var alignmentModel: EpisodeAlignmentModel?
    @ObservationIgnored private var pendingSeparateWorkspace: EpisodeBottomPaneContent?
    var cleanupModel: EpisodeCleanupModel? {
        didSet {
            if cleanupModel != nil, let pending = pendingSeparateWorkspace {
                pendingSeparateWorkspace = nil
                openWorkspace(pending, separateWindow: true)
            }
        }
    }
    private var listeningStates: [EpisodeID: EpisodeListeningState] = [:]

    func alignmentWorkspaceDidDisappear() {
        let active = alignmentModel
        let keepsProduction = mixerPresentation.isDetached && active?.listeningMode == .productionMix
        cleanupModel?.cancel(preservingWorkspacePlayback: keepsProduction)
        if active?.listeningMode != .productionMix { active?.stopAudition() }
    }

    func listeningState(for episode: EpisodeID) -> EpisodeListeningState {
        if let existing = listeningStates[episode] { return existing }
        let value = EpisodeListeningState()
        value.restoreWorkspace(from: EpisodeWorkspaceViewStore(
            defaults: PersistenceEnvironment.preferences, show: store.residentModel.show.id, episode: episode,
            namespace: PersistenceEnvironment.isUITestRun ? "ui-tests" : "standard"))
        listeningStates[episode] = value
        return value
    }

    private func persistWorkspacePanels() {
        guard let episode = boundEpisodeID else { return }
        let listening = listeningState(for: episode)
        var view = listening.workspace
        view.destination = destination.rawValue
        view.inspector = workspaceInspector.rawValue
        view.inspectorPresented = inspectorPresented
        view.recordingsPresented = recordingsPresented
        listening.workspace = view
    }
    /// Presentation-only Review selection shared by the linked transcript and inspector panes.
    private let reviewPresentationState = TranscriptReviewState()
    var reviewState: TranscriptReviewState {
        if let reviewBinding, !isCurrentSelectedPrimaryTranscript(reviewBinding) { invalidateBoundReview() }
        return reviewPresentationState
    }
    @ObservationIgnored private var reviewBinding: SelectedPrimaryTranscriptBinding?
    /// Keep the originating Setup identity while Review replaces its view in the hierarchy.
    @ObservationIgnored private weak var activeReviewSetup: EpisodeSetupModel?
    @ObservationIgnored private var reviewSelectionGeneration: UInt64 = 0
    @ObservationIgnored private var reviewWindowClosed = false
    /// Selection changes count as user interactions (WW-007 timing) only after the window's first passes.
    @ObservationIgnored private var reportsInteractions = false
    @ObservationIgnored private let residencyOwner = UUID()
    @ObservationIgnored private var pinnedEpisode: EpisodeID?

    let store: ShowDocumentStore
    /// Nil only for Library's episode-management state.
    let boundEpisodeID: EpisodeID?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var fallbackStatus: NativeDocumentStatusObserver?

    init(store: ShowDocumentStore, episodeID: EpisodeID? = nil) {
        self.store = store
        boundEpisodeID = episodeID
        sidebarSelection = (episodeID ?? store.episodeSummaries.first?.id).map { .episode($0) }
        if let episodeID {
            let view = listeningState(for: episodeID).workspace
            destination = ShowDestination(rawValue: view.destination).flatMap {
                $0.isAvailableInThisVersion ? $0 : nil
            } ?? .alignment
            workspaceInspector = WorkspaceInspector(rawValue: view.inspector) ?? .recording
            inspectorPresented = view.inspectorPresented
            if view.recordingsPresented {
                bottomPaneContent = .recordings
                bottomPanePresented = true
            }
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "WWUITestHooks"),
           UserDefaults.standard.bool(forKey: "WWUITestReviewBindingFixture"),
           store.residentModel.show.title == "Synthetic Review Binding Fixture",
           let first = store.residentModel.episodes.first, first.sources.isEmpty {
            let speaker = Speaker(name: "Synthetic review speaker")
            let source = SourceRecord(
                displayNameHint: "Synthetic review fixture Primary",
                role: .primary, roleConfirmation: .userConfirmed
            )
            var model = store.residentModel
            model.speakers.append(speaker)
            model.episodes[0].sources.append(source)
            model.episodes[0].speakerAssignments.append(SpeakerAssignment(
                speakerID: speaker.id,
                primary: ChannelReference(sourceID: source.id, statedChannel: 0),
                primaryConfirmation: .userConfirmed
            ))
            store.replaceLoadedModel(model)
        }
        #endif
        updateEpisodePin()
    }

    private func updateEpisodePin() {
        guard !reviewWindowClosed, pinnedEpisode != selectedEpisodeID else { return }
        let previous = pinnedEpisode
        pinnedEpisode = selectedEpisodeID
        if let previous { store.unpinEpisode(previous, owner: residencyOwner) }
        if let pinnedEpisode { store.pinEpisode(pinnedEpisode, owner: residencyOwner) }
    }

    // MARK: - Status

    var statusProvider: DocumentStatusProviding {
        if let provider = store.document as? DocumentStatusProviding { return provider }
        if let fallbackStatus { return fallbackStatus }
        let observer = NativeDocumentStatusObserver(document: store.document)
        fallbackStatus = observer
        return observer
    }

    var saveStatus: DocumentSaveStatus { statusProvider.saveStatus }

    var presentation: SaveStatusPresentation {
        SaveStatusPresentation(saveStatus, showName: store.residentModel.show.title)
    }

    /// ST-14: read-only states disable every editing command.
    var isReadOnly: Bool {
        saveStatus.state.isReadOnly || store.document?.isViewingForEditing == true
    }

    // MARK: - Selection

    var selectedEpisodeID: EpisodeID? {
        if let boundEpisodeID { return boundEpisodeID }
        if case .episode(let id) = sidebarSelection { return id }
        return nil
    }

    var selectedEpisode: Episode? { selectedEpisodeID.flatMap { store.residentModel.episode($0) } }

    /// Keeps the selection valid after undo/redo or deletion elsewhere (IA §9: fall back to the first).
    func reconcileSelection(previousOrder: [EpisodeID]) {
        if let boundEpisodeID {
            if !store.containsEpisode(boundEpisodeID) { invalidateBoundReview() }
            return
        }
        guard case .episode(let id) = sidebarSelection, !store.containsEpisode(id) else {
            if sidebarSelection == nil, let first = store.episodeSummaries.first { sidebarSelection = .episode(first.id) }
            return
        }
        let episodes = store.episodeSummaries
        if let oldIndex = previousOrder.firstIndex(of: id), !episodes.isEmpty {
            sidebarSelection = .episode(episodes[min(oldIndex, episodes.count - 1)].id)
        } else {
            sidebarSelection = episodes.first.map { .episode($0.id) }
        }
    }

    // MARK: - Episode commands

    var canEdit: Bool { !isReadOnly && (boundEpisodeID == nil || selectedEpisode != nil) }

    func newEpisode() {
        guard boundEpisodeID == nil else { return }
        guard canEdit else { return }
        let episode = store.nextNewEpisode
        if store.apply(UndoActionName.newEpisode, { model throws(DomainError) in try model.addingEpisode(episode) }) {
            sidebarSelection = .episode(episode.id)
            renamingEpisodeID = episode.id
        }
    }

    func renameSelectedEpisode() {
        guard canEdit, let id = selectedEpisodeID else { return }
        if boundEpisodeID != nil {
            showEpisodeInfo()
            return
        }
        renamingEpisodeID = id
    }

    @discardableResult
    func commitRename(_ id: EpisodeID, to title: String) -> Bool {
        renamingEpisodeID = nil
        guard let episode = store.residentModel.episode(id) else { return false }
        guard title != episode.title else { return true }
        return store.apply(UndoActionName.renameEpisode) { model throws(DomainError) in try model.renamingEpisode(id, to: title) }
    }

    func deleteSelectedEpisode() {
        guard canEdit, let id = selectedEpisodeID, let episode = store.episodeSummaries.first(where: { $0.id == id }) else { return }
        let wording = ConfirmationWording.deleteEpisode(episode.title)
        let order = store.episodeSummaries.map(\.id)
        Task {
            guard await Dialogs.confirm(in: window, message: wording.message, informative: wording.informative, confirmTitle: wording.button,
                                        destructiveIsDefault: true) else { return }
            if store.removeEpisode(episode.id) {
                reconcileSelection(previousOrder: order)
                announce("Deleted \(episode.title)")
            }
        }
    }

    func canMoveSelectedEpisode(by offset: Int) -> Bool {
        guard canEdit, let id = selectedEpisodeID else { return false }
        return store.canMoveEpisode(id, by: offset)
    }

    func moveSelectedEpisode(by offset: Int) {
        guard canMoveSelectedEpisode(by: offset), let id = selectedEpisodeID else { return }
        store.moveEpisode(id, by: offset)
    }

    func moveEpisodes(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard canEdit else { return }
        store.moveEpisodes(fromOffsets: source, toOffset: destination)
    }

    /// Episode › Episode Info (⌘I): show the inspector and focus Title (a user-initiated focus move).
    func showEpisodeInfo() {
        if selectedEpisodeID == nil, let first = store.episodeSummaries.first { sidebarSelection = .episode(first.id) }
        guard selectedEpisodeID != nil else { return }
        if destination == .review || destination == .alignment {
            select(.setup)
        }
        inspectorPresented = true
        titleFocusRequest += 1
    }

    // MARK: - View commands

    func select(_ destination: ShowDestination) {
        if destination == .export { requestExport(); return }
        let changed = self.destination != destination
        #if DEBUG
        if changed, destination == .review,
           UserDefaults.standard.bool(forKey: "WWUITestHooks"),
           UserDefaults.standard.bool(forKey: "WWUITestReviewBindingFixture"),
           store.residentModel.show.title == "Synthetic Review Binding Fixture",
           let setup = EpisodeSetupViewController.controller(for: window)?.model,
           let binding = setup.captureSelectedPrimaryTranscriptReviewBinding() {
            presentSelectedPrimaryTranscript(
                SelectedPrimaryTranscriptReviewInput(
                    primarySourceID: binding.primary.sourceID.description,
                    primarySourceName: binding.sourceName,
                    segments: [.init(
                        id: "synthetic-bound-segment",
                        text: "Synthetic fixture A sentence",
                        words: [.init(id: "synthetic-word", text: "Synthetic", sourceFrameRange: nil)]
                    )]
                ), boundTo: binding
            )
        }
        #endif
        self.destination = destination
        if changed, let panel = destination.blockedPanel {
            announce(panel.heading)
        }
    }

    func showReviewSetup() {
        if selectedEpisodeID == nil {
            sidebarSelection = store.episodeSummaries.first.map { .episode($0.id) }
        }
        select(.setup)
    }

    /// Captured only from the single speaker selected in this window's on-screen Setup.
    /// The token is not a source handle and grants no media access or edit authority.
    struct SelectedPrimaryTranscriptBinding {
        let showID: ShowID
        let episodeID: EpisodeID
        let speakerID: SpeakerID
        let primary: ChannelReference
        let sourceName: String
        let modelGeneration: UInt64
        let selectionGeneration: UInt64
        let speakerSelectionGeneration: UInt64
        fileprivate let setup: EpisodeSetupModel
    }

    func captureSelectedPrimaryTranscript(from setup: EpisodeSetupModel) -> SelectedPrimaryTranscriptBinding? {
        guard !reviewWindowClosed, destination == .setup, let window, setup.window() === window, setup.isOnScreen,
              EpisodeSetupViewController.controller(for: window)?.model === setup,
              activeReviewSetup == nil || activeReviewSetup === setup,
              setup.store === store, setup.episodeID == selectedEpisodeID,
              setup.speakerSelection.count == 1, let speakerID = setup.speakerSelection.first,
              store.residentModel.speaker(speakerID) != nil,
              let episode = selectedEpisode, let assignment = episode.assignment(for: speakerID),
              let primary = assignment.primary, assignment.primaryConfirmation == .userConfirmed,
              let channel = primary.channel.value, channel >= 0,
              let source = episode.source(primary.sourceID), source.role == .primary,
              source.roleConfirmation == .userConfirmed else { return nil }
        activeReviewSetup = setup
        return SelectedPrimaryTranscriptBinding(
            showID: store.residentModel.show.id, episodeID: episode.id, speakerID: speakerID,
            primary: primary, sourceName: source.displayNameHint,
            modelGeneration: store.modelGeneration, selectionGeneration: reviewSelectionGeneration,
            speakerSelectionGeneration: setup.speakerSelectionGeneration, setup: setup
        )
    }

    /// Recheck after every await; a source with the same model bytes after undo is still stale.
    func isCurrentSelectedPrimaryTranscript(_ binding: SelectedPrimaryTranscriptBinding) -> Bool {
        guard !reviewWindowClosed, binding.setup.store === store,
              activeReviewSetup === binding.setup,
              destination == .review || (destination == .setup && binding.setup.isOnScreen
                  && EpisodeSetupViewController.controller(for: window)?.model === binding.setup),
              binding.setup.window() === window, binding.setup.episodeID == binding.episodeID,
              binding.setup.speakerSelectionGeneration == binding.speakerSelectionGeneration,
              binding.setup.speakerSelection == [binding.speakerID],
              store.modelGeneration == binding.modelGeneration,
              reviewSelectionGeneration == binding.selectionGeneration,
              store.residentModel.show.id == binding.showID,
              selectedEpisodeID == binding.episodeID,
              store.residentModel.speaker(binding.speakerID) != nil,
              let episode = selectedEpisode, let assignment = episode.assignment(for: binding.speakerID),
              assignment.primary == binding.primary, assignment.primaryConfirmation == .userConfirmed,
              let channel = binding.primary.channel.value, channel >= 0,
              let source = episode.source(binding.primary.sourceID), source.role == .primary,
              source.roleConfirmation == .userConfirmed,
              source.displayNameHint == binding.sourceName else { return false }
        return true
    }

    func setupModelDidAttach(_ setup: EpisodeSetupModel) {
        if let activeReviewSetup, activeReviewSetup !== setup { invalidateBoundReview() }
        activeReviewSetup = setup
    }

    private func invalidateBoundReview() {
        guard reviewBinding != nil else { return }
        reviewBinding = nil
        reviewPresentationState.present(.refusal(TranscriptReviewPresentation.ValidationError.missingPrimarySource.refusal))
    }

    func reviewModelDidChange() {
        invalidateBoundReview()
        cleanupModel?.modelDidChange()
        reviewPresentation.modelDidChange()
        workbenchPresentation.modelDidChange()
    }

    func reviewSpeakerSelectionDidChange() { invalidateBoundReview() }

    func reviewWindowDidClose() {
        guard !reviewWindowClosed else { return }
        reviewWindowClosed = true
        cleanupModel?.cancel()
        cleanupModel = nil
        invalidateBoundReview()
        mixerPresentation.originDidClose()
        reviewPresentation.originDidClose()
        workbenchPresentation.originDidClose()
        setupController?.model.stopObserving()
        setupController = nil
        alignmentModel?.suspend()
        alignmentModel = nil
        if let pinnedEpisode { store.unpinEpisode(pinnedEpisode, owner: residencyOwner) }
        pinnedEpisode = nil
    }

    /// The only handoff point for a future source-bound, in-process transcript producer.
    /// A late or unbound result is refused; calling this never opens a source or invokes inference.
    func presentSelectedPrimaryTranscript(
        _ input: SelectedPrimaryTranscriptReviewInput, boundTo binding: SelectedPrimaryTranscriptBinding
    ) {
        guard isCurrentSelectedPrimaryTranscript(binding),
              SourceID(uuidString: input.primarySourceID) == binding.primary.sourceID,
              input.primarySourceName == binding.sourceName else {
            invalidateBoundReview()
            reviewPresentationState.present(.refusal(TranscriptReviewPresentation.ValidationError.missingPrimarySource.refusal))
            return
        }
        switch TranscriptReviewPresentation.validate(input) {
        case .success(let transcript):
            reviewBinding = binding
            reviewPresentationState.present(.supplied(transcript))
        case .failure(let error):
            invalidateBoundReview()
            reviewPresentationState.present(.refusal(error.refusal))
        }
    }

    func toggleSidebar() {
        sidebarVisibility = sidebarVisibility == .detailOnly ? .all : .detailOnly
    }

    var isSidebarShown: Bool { sidebarVisibility != .detailOnly }

    func toggleInspector() { inspectorPresented.toggle() }

    func showSaveStatus() { saveStatusPopoverShown = true }

    /// Incremented to move keyboard focus to the save-status item (e.g. when Save a Copy Elsewhere… finishes or is
    /// canceled, accessibility-acceptance T28: "Focus returns to the save-status item").
    private(set) var saveStatusFocusRequest = 0

    func focusSaveStatus() { saveStatusFocusRequest += 1 }

    // MARK: - Save-status actions

    func saveShow(_ sender: Any?) {
        guard let document = store.document else { return }
        explicitSavePending = true
        document.save(sender)
    }

    func perform(_ action: SaveStatusAction) {
        if let handler = store.document as? DocumentStatusActionHandling, handler.performSaveStatusAction(action, from: window) {
            return
        }
        guard let document = store.document else { return }
        switch action {
        case .saveNow, .tryAgain, .checkAgain:
            document.save(nil)
        case .saveACopy, .saveACopyElsewhere, .duplicate:
            document.duplicate(nil)
        case .showInFinder, .showKeptFiles:
            if let url = document.presentedFileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case .autosaveSettings:
            SettingsWindowController.show(pane: .general)
        case .closeShow:
            CommandRouter.closeAllWindows(of: document)
        case .keepThisVersion:
            dismissedMessageBar = presentation.messageBar?.heading
        case .revertToEarlierVersion:
            document.browseVersions(nil)
        case .cancelSave, .resolve, .details, .showDetails, .updateFormat:
            break
        }
    }

    // MARK: - Unsaved-changes recovery offer (C2b, #84)

    var editCheckpointOffer: (state: EditCheckpointOfferState, presentation: EditCheckpointOfferPresentation)? {
        guard let provider: EditCheckpointOfferProviding = store.document, let state = provider.editCheckpointOfferState else { return nil }
        return (state, EditCheckpointOfferPresentation(state, showName: store.residentModel.show.title))
    }

    /// Discard and Dismiss ask first (Cancel on Esc, no destructive default); the others act directly.
    func performEditCheckpointAction(_ action: EditCheckpointAction) {
        guard let provider: EditCheckpointOfferProviding = store.document, let state = provider.editCheckpointOfferState else { return }
        guard let wording = EditCheckpointOfferPresentation.confirmation(for: action, state: state) else {
            provider.performConfirmedEditCheckpointAction(action)
            if action == .restore { announce("Restored unsaved changes") }
            return
        }
        Task {
            guard await Dialogs.confirm(in: window, message: wording.message, informative: wording.informative, confirmTitle: wording.button,
                                        destructive: action == .discard, destructiveIsDefault: false) else { return }
            provider.performConfirmedEditCheckpointAction(action)
        }
    }

    func editCheckpointOfferDidAppear(_ presentation: EditCheckpointOfferPresentation) {
        guard announcedEditCheckpointHeading != presentation.heading else { return }
        announcedEditCheckpointHeading = presentation.heading
        announce(presentation.announcement)
    }

    /// Announces save-state changes per states §7 (first failure once, explicit/after-retry "Saved").
    func saveStateDidChange(from old: DocumentSaveState, to new: DocumentSaveState) {
        if let text = SaveStatusPresentation.announcement(from: old, to: new, showName: store.residentModel.show.title, explicitSave: explicitSavePending) {
            announce(text)
        }
        if new.isCoherentlySaved || new.announcementIsTerminalFailure { explicitSavePending = false }
        // P6 ordering: the library learns a show's new title only after coherent disk truth (D1).
        if new.isCoherentlySaved {
            let model = store.residentModel
            LibraryUIStore.shared.showDidSaveCoherently(id: model.show.id, model: model, fileURL: store.document?.fileURL,
                                                       catalogSummary: store.librarySummary)
        }
    }

    func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }

    // MARK: - Window

    func attachForLibrary(to window: NSWindow?) {
        self.window = window
        isWindowAttached = true
        DispatchQueue.main.async { [weak self] in self?.reportsInteractions = true }
    }

    func attach(to window: NSWindow) {
        self.window = window
        ShowWindowRegistry.register(self, for: window)
        observeBecomingKey(window)
        observeClosing(window)
        observeFixturePlacement(window)
        // Window chrome and bridging must not change while AppKit/SwiftUI are attaching and laying out the
        // view (re-entrant constraint updates); apply them on the next main-queue turn.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            let interval = OpenSignposts.begin("window.attach")
            defer { OpenSignposts.end(interval) }
            // The attach pass through its commit (the acceptance lane's show.open endpoint).
            OpenSignposts.endAfterCommit(OpenSignposts.begin("window.attachCommit"))
            self.isWindowAttached = true
            // Deferred open work (C2b offer scan, provider versions) on every display path, including windows
            // restored at launch, which never go through showWindows().
            self.store.document?.windowDidAttach()
            if let hosting = window.contentViewController as? NSHostingController<ShowWorkspaceView> {
                hosting.sceneBridgingOptions = [.toolbars]
            }
            window.contentView?.setAccessibilityLabel("Show")
            window.toolbarStyle = .unified
            LaunchFixtures.placeForTesting(window)
            window.setAccessibilityIdentifier("ww.show.window")
            Responsiveness.showWindowAttached()
            DispatchQueue.main.async { self.reportsInteractions = true }
            self.updateSubtitle()
            // Library bookkeeping (location, summary, Last Opened, recents) updates and re-renders the Library
            // window. It runs after this window's first commit so it doesn't delay the show appearing. It reads the
            // document's state when it runs (so a save in between is never recorded over by an older title).
            let store = self.store
            OpenSignposts.afterFirstFrame { [weak self] in
                let model = store.residentModel
                let hasUnsavedChanges = (self?.saveStatus.hasUnsavedChanges ?? false) || store.document?.hasUnsavedModelChanges == true
                OpenSignposts.measure("library.showDidOpen") {
                    LibraryUIStore.shared.showDidOpen(id: model.show.id, model: model, fileURL: store.document?.presentedFileURL,
                                                      hasUnsavedChanges: hasUnsavedChanges, catalogSummary: store.librarySummary)
                }
            }
        }
    }

    @ObservationIgnored private var becameKeyObserver: NotificationObservation?
    @ObservationIgnored private var closingObserver: NotificationObservation?
    @ObservationIgnored private var fixturePlacementObservers: [NotificationObservation] = []

    private func observeClosing(_ window: NSWindow) {
        closingObserver = NotificationObservation(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                self?.reviewWindowDidClose()
                if let window { ShowWindowRegistry.unregister(window) }
            }
        })
    }

    private func observeFixturePlacement(_ window: NSWindow) {
        #if DEBUG
        fixturePlacementObservers = [
            NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didEndSheetNotification
        ].map { name in
            NotificationObservation(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                [weak window] _ in
                DispatchQueue.main.async { [weak window] in
                    guard let window, window.isVisible,
                          let visible = NSScreen.screens.first?.visibleFrame,
                          !visible.contains(window.frame) else { return }
                    LaunchFixtures.placeForTesting(window)
                }
            })
        }
        #endif
    }

    /// #159: an older-format show whose D14 sheet couldn't appear yet (a background tab, a minimized or restored
    /// window) is asked when this window becomes key: its tab is selected, it's un-minimized or brought forward.
    private func observeBecomingKey(_ window: NSWindow) {
        becameKeyObserver = NotificationObservation(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.window === window else { return }
                #if DEBUG
                if let visible = NSScreen.screens.first?.visibleFrame, !visible.contains(window.frame) {
                    DispatchQueue.main.async { [weak window] in
                        if let window, window.isVisible { LaunchFixtures.placeForTesting(window) }
                    }
                }
                #endif
                self.store.document?.presentFormatUpdatePromptIfNeeded(preferring: window)
            }
        })
    }

    /// IA-06: retain show/episode context alongside the running app's version and build.
    func updateSubtitle() {
        if boundEpisodeID != nil {
            window?.title = store.episodeSummaries.first { $0.id == boundEpisodeID }
                .map(ShowSidebarPresentation.episodeRowTitle) ?? "Episode Unavailable"
            window?.subtitle = AppBuildIdentity.current.subtitle(context: store.residentModel.show.title)
            return
        }
        window?.subtitle = AppBuildIdentity.current.subtitle(
            context: ShowSidebarPresentation.windowSubtitle(model: store.residentModel, selectedEpisode: selectedEpisodeID)
        )
    }
}

extension DocumentSaveState {
    fileprivate var announcementIsTerminalFailure: Bool {
        switch self {
        case .notConfirmed, .locationUnavailable, .diskFull, .failed, .canceled, .conflict: true
        default: false
        }
    }
}

/// Finds the per-window state for the key/main show window (menu routing).
@MainActor
enum ShowWindowRegistry {
    private static var states: [ObjectIdentifier: WeakState] = [:]

    private struct WeakState {
        weak var state: ShowWindowState?
    }

    static func register(_ state: ShowWindowState, for window: NSWindow) {
        states = states.filter { $0.value.state != nil }
        states[ObjectIdentifier(window)] = WeakState(state: state)
    }

    static func unregister(_ window: NSWindow) {
        states.removeValue(forKey: ObjectIdentifier(window))
    }

    static func state(for window: NSWindow?) -> ShowWindowState? {
        guard let window else { return nil }
        return states[ObjectIdentifier(window)]?.state
    }

    static func states(for document: NSDocument) -> [ShowWindowState] {
        document.windowControllers.compactMap { state(for: $0.window) }
    }

    static func states(for store: ShowDocumentStore) -> [ShowWindowState] {
        states = states.filter { $0.value.state != nil }
        var seen: Set<ObjectIdentifier> = []
        return states.values.compactMap(\.state).filter {
            $0.store === store && seen.insert(ObjectIdentifier($0)).inserted
        }
    }
}

/// Removes a block-based notification observer when the owner goes away (or replaces it).
final class NotificationObservation {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) { self.token = token }

    deinit { NotificationCenter.default.removeObserver(token) }
}
