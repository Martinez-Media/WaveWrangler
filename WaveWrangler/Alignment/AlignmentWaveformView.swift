import SwiftUI
import WWAlignPipeline
import WWCommonEdit
import WWCore

struct AlignmentWaveformView: View {
    @Bindable var model: EpisodeAlignmentModel
    var cleanup: EpisodeCleanupModel? = nil
    var showTranscript: () -> Void = {}
    let showInspector: () -> Void
    var sourceEditingEnabled = true
    var workspaceState: ShowWindowState? = nil
    #if DEBUG
    var trackVisibilityChanged: ((SourceID, Bool) -> Void)?
    var fitGeometryChanged: ((Double, Double, Double, Int) -> Void)?
    #endif
    @Environment(\.displayScale) private var displayScale
    @FocusState private var waveformFocused: Bool
    @State private var dragSession: AlignmentWaveformDrag?
    private var layout: AlignmentWaveformLayout {
        get { model.listening.workspace.layout }
        nonmutating set { model.listening.workspace.layout = newValue }
    }
    private var normalizeView: Bool {
        get { model.listening.workspace.normalizeView }
        nonmutating set { model.listening.workspace.normalizeView = newValue }
    }
    private var showProposedAlignment: Bool {
        get { model.listening.workspace.showProposedAlignment }
        nonmutating set { model.listening.workspace.showProposedAlignment = newValue }
    }
    private var laneHeight: Double {
        get { fillsSpace ? fittedLaneHeight : model.listening.workspace.laneHeight }
        nonmutating set {
            model.listening.workspace.fillSpace = false
            model.listening.workspace.laneHeight = min(220, max(64, newValue))
        }
    }
    private var fillsSpace: Bool { model.listening.workspace.fillSpace }
    @State private var fittedLaneHeight = AudioTimelineTrackFit.minimumHeight
    @State private var trackViewportHeight = 0.0
    @State private var trackMeasuredHeight = 0.0
    @State private var fitMeasurement = AudioTimelineFitMeasurement()
    @State private var trackScrollPosition = ScrollPosition(y: 0)
    @State private var trackContentWidth: CGFloat = 0
    @State private var hoveringMovableWaveform = false
    @State private var handCursorPushed = false
    @State private var confirmingExtension = false
    @State private var confirmingAdaptiveAcceptance = false
    @State private var confirmingAdaptiveRestoration = false
    @State private var newGroupSource: SourceRecord?
    @State private var dropCanvasFrame: CGRect = .zero
    @State private var trackContentFrame: CGRect = .zero
    @State private var trackViewportFrame: CGRect = .zero
    @Bindable private var settings = AppSettings.shared
    private var primaryClock: EpisodeClock { settings.controlBar.primaryClock }
    private var headerComponents: Set<ControlBarConfiguration.HeaderComponent> {
        settings.controlBar.headerComponents(in: layout)
    }

    private let headerWidth: CGFloat = 190
    private var processingOperation: TrackProcessingOperation? {
        .current(alignment: model, cleanup: cleanup)
    }
    private var hasRecordings: Bool { model.audioEditor.episode?.alignmentSources.isEmpty == false }

    private typealias WaveformTrackDrawing = AudioTimelineWaveformDrawing
    private enum ScrollTarget: Hashable {
        case source(SourceID, SpeakerID?)
    }

    private var groups: [RecorderGroupID] {
        var seen: Set<RecorderGroupID> = []
        return model.waveformTracks.compactMap { seen.insert($0.group).inserted ? $0.group : nil }
    }

    private var visibleTracks: [AlignmentWaveformTrack] {
        guard layout == .speakersOnly else { return model.waveformTracks }
        let eligible = model.primaryWaveformSources
        return model.waveformTracks.filter { eligible.contains($0.id) }
    }
    private var activeSourceID: SourceID? {
        if let selected = model.selectedWaveformSource, visibleTracks.contains(where: { $0.id == selected }) {
            return selected
        }
        return visibleTracks.first?.id
    }

    private func hasWaveformSamples(_ track: AlignmentWaveformTrack) -> Bool {
        model.hasVisibleWaveformStrokes(for: track)
            || model.waveformOverviewStrokes[track.id]?.isEmpty == false
    }

    private var fittedRowCount: Int {
        recordingFittedRowCount + model.audioEditor.tracks.count
    }

    private var recordingFittedRowCount: Int {
        switch layout {
        case .overlay:
            AlignmentWaveformProjection.speakerGroups(
                tracks: visibleTracks, speakerForSource: model.trackSpeakerID).count
        case .speakersOnly:
            model.primaryWaveformGroups.reduce(0) { count, group in
                count + group.tracks.filter(hasWaveformSamples).count
            }
        case .speaker:
            visibleTracks.filter(hasWaveformSamples).count
        case .recorderGroup:
            visibleTracks.filter {
                !model.listening.collapsedRecorders.contains($0.group) && hasWaveformSamples($0)
            }.count
        }
    }

    private var trackContent: some View {
        AudioTimelineTrackStack(fits: fillsSpace, spacing: 8) {
                if model.audioEditor.episode?.sources.isEmpty == true,
                   model.audioEditor.tracks.isEmpty, let workspaceState {
                    HStack(spacing: 12) {
                        Text("Audio Track").font(.caption).foregroundStyle(.secondary)
                            .frame(width: headerWidth, alignment: .leading)
                        VStack(spacing: 12) {
                            Text("Add audio or recordings to begin").font(.title2).accessibilityAddTraits(.isHeader)
                            Text("Add Audio creates independent timeline clips. Import recordings to organize recorder groups and speakers.")
                                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            HStack {
                                Button("Add Audio Clip…") { model.addAudio(in: workspaceState) }
                                    .accessibilityIdentifier("ww.show.empty.addAudio")
                                Button("Add recordings…") { workspaceState.recordingsPresented = true }
                                    .accessibilityIdentifier("ww.show.empty.addRecordings")
                            }.disabled(!sourceEditingEnabled)
                            Text("Drop local audio files here to review sequential clips at the drop position.")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("ww.audioDrop.empty")
                        }
                        .frame(maxWidth: .infinity, minHeight: 160)
                        .modifier(fileDropTarget())
                    }.padding(8)
                }
                if model.waveformMap == nil, model.pendingWaveformMove == nil,
                   !model.waveformTracks.isEmpty {
                    if model.hasAcceptedRevision {
                        Text("Accepted timing is unavailable for these sources; it cannot be used for another match.")
                            .font(.caption).foregroundStyle(.secondary)
                        resetAction
                    } else {
                        Button("Place groups at source time") { model.placeGroupsAtSourceTime() }
                            .disabled(model.isWorking)
                            .accessibilityIdentifier("alignment.waveforms.placeInitial")
                        Text("Start at source time, then align recorder groups. The reference stays fixed.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(model.audioEditor.tracks) { track in
                    AudioClipTrackView(editor: model.audioEditor, track: track,
                        start: model.waveformStartSeconds, duration: model.waveformDurationSeconds,
                        playhead: model.waveformPlayheadSeconds, height: laneHeight, headerWidth: headerWidth,
                        normalized: normalizeView, projection: model.presentationTimeline,
                        listening: model.listening,
                        workspaceState: workspaceState, showInspector: showInspector)
                }
                if hasRecordings, model.waveformTracks.isEmpty, model.audioEditor.tracks.isEmpty,
                   model.waveformNavigationEndSeconds > 0 {
                    ContentUnavailableView(
                        "No audio in this window",
                        systemImage: "waveform",
                        description: Text("Zoom out, pan the ruler, or enter an aligned time. Recordings that failed to load are listed below.")
                    )
                    .frame(minHeight: 200)
                } else if hasRecordings && visibleTracks.isEmpty && model.audioEditor.tracks.isEmpty
                            && (layout == .overlay || layout == .speakersOnly) {
                    ContentUnavailableView(
                        "No waveforms showing",
                        systemImage: "waveform",
                        description: Text(layout == .speakersOnly
                            ? "Choose speaker Primary tracks in Recordings & Speakers, or refresh audio."
                            : "Enable a recorder and track below, or refresh audio to load a measured window.")
                    )
                    .frame(minHeight: 200)
                } else {
                VStack(spacing: 0) {
                if let cleanup, !model.isSourceTimePreview, !cleanup.activeManualCuts.isEmpty {
                    AudioTimelineTrackRow(headerWidth: headerWidth) {
                        Label("Global cuts", systemImage: "scissors")
                            .font(.caption.weight(.semibold))
                    } content: {
                        ManualCutMarkers(model: cleanup) {
                            if let track = visibleTracks.first(where: { $0.id == activeSourceID }) ?? visibleTracks.first {
                                model.selectWaveform(track)
                                cleanup.selectedSpeaker = model.trackSpeakerID(track.id)
                            }
                        }
                        .frame(height: 24)
                    }
                    .padding(.horizontal, 8)
                }
                Group {
                if layout == .overlay {
                    overlay
                } else if layout == .speakersOnly {
                    ForEach(model.primaryWaveformGroups) { speakerLanes($0) }
                } else if layout == .speaker {
                    ForEach(AlignmentWaveformProjection.speakerGroups(
                        tracks: visibleTracks, speakerForSource: model.trackSpeakerID
                    )) { speakerGroup in
                        speakerLanes(speakerGroup)
                    }
                } else {
                    ForEach(groups, id: \.self) { group in
                        groupLane(group)
                    }
                }
                }
                .overlay {
                    if let cleanup, !model.isSourceTimePreview {
                        GlobalCutGuides(model: cleanup)
                            .padding(.leading, headerWidth + 16)
                            .padding(.trailing, 8)
                    }
                }
                }
                }
                if layout == .overlay { recordings }
                if !model.ungroupedSources.isEmpty { ungroupedSection }
                if let cleanup {
                    let inactive = cleanup.manualCuts.count - cleanup.activeManualCuts.count
                    if inactive > 0 {
                        Label("\(inactive) saved cuts are inactive because accepted alignment changed. Undo the timing change to recover their original alignment.",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }

                    if let error = cleanup.error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                }
                if hasRecordings {
                    ForEach(model.waveformRefusals) { refusal in
                        Label("\(refusal.name): \(refusal.reason)", systemImage: "exclamationmark.triangle")
                            .accessibilityLabel("\(refusal.name), \(refusal.reason)")
                            .accessibilityIdentifier("alignment.waveforms.refusal.\(refusal.id)")
                    }
                }
                if hasRecordings, model.waveformTracks.isEmpty, model.audioEditor.tracks.isEmpty {
                    Text("Refresh audio reads a bounded portion of authorized, grouped recordings. Review older recordings' access in Recordings & Speakers.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = model.audioEditor.error {
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
                            .accessibilityIdentifier("ww.audioClip.error")
                }
                if hasRecordings {
                    ForEach(model.waveformOverviewRefusals) { refusal in
                        Label("\(refusal.name): \(refusal.reason)", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                    }
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { trackContentWidth = $0 }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { trackContentFrame = $0 }
        .onGeometryChange(for: AudioTimelineFitMeasurement.self) {
            AudioTimelineFitMeasurement(laneHeight: laneHeight, contentHeight: $0.size.height, rows: fittedRowCount)
        } action: {
            fitMeasurement = $0
            trackMeasuredHeight = $0.contentHeight
        }
    }

    private func fileDropTarget() -> AudioTimelineFileDropTarget {
        .init(importer: model.audioEditor.importer, state: workspaceState,
              start: model.waveformStartSeconds, duration: model.waveformDurationSeconds,
              projection: model.presentationTimeline, track: .newTrack,
              measureCanvas: { dropCanvasFrame = $0 })
    }

    private func refitTracks() {
        #if DEBUG
        fitGeometryChanged?(fitMeasurement.laneHeight, trackViewportHeight,
                            fitMeasurement.contentHeight, fitMeasurement.rows)
        #endif
        guard fillsSpace, fitMeasurement.laneHeight == fittedLaneHeight,
              fitMeasurement.rows == fittedRowCount,
              let height = AudioTimelineTrackFit.height(
            current: fitMeasurement.laneHeight, viewport: trackViewportHeight, content: fitMeasurement.contentHeight,
            rows: fitMeasurement.rows, scale: displayScale) else { return }
        fittedLaneHeight = height
    }

    var body: some View {
        VStack(spacing: 0) {
            timelineChrome
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            if let workspaceState, workspaceState.bottomPanePresented {
                VSplitView {
                    trackViewport.frame(minHeight: 64)
                    AlignmentWorkspace.AlignmentBottomPane(state: workspaceState, model: model)
                }
                .frame(minHeight: 0)
                .clipped()
            } else {
                trackViewport
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable(interactions: .edit)
        .focused($waveformFocused)
        .focusEffectDisabled()
        .task(id: AudioTimelineFitRequest(enabled: fillsSpace, measurement: fitMeasurement, viewport: trackViewportHeight)) {
            await Task.yield()
            guard !Task.isCancelled else { return }
            refitTracks()
        }
        .modifier(floatingToolbar)
        .onChange(of: layout, initial: true) { _, value in
            clearHandCursor()
            if value == .speakersOnly { model.muteNonPrimaryTracks() }
        }
        .onChange(of: fillsSpace) { _, enabled in
            if enabled {
                fittedLaneHeight = AudioTimelineTrackFit.minimumHeight
                model.listening.workspace.trackScrollOffset = 0
                trackScrollPosition.scrollTo(y: 0)
            }
        }
        .onChange(of: model.listening.effectiveTool) { _, _ in
            if dragSession != nil { cancelGroupDrag() }
            model.audioEditor.cancelAutomationGesture()
            clearHandCursor()
        }
        .onDisappear { clearHandCursor() }
        .sheet(item: $newGroupSource) { source in
            SetupNameForm(
                context: NameSheetContext(kind: .newGroup, initial: "", assigning: [source.id]),
                cancel: { newGroupSource = nil },
                apply: { name in
                    model.groupUngroupedSource(source.id, newName: name)
                    newGroupSource = nil
                }
            )
        }
    }

    private var trackViewport: some View {
        ScrollViewReader { proxy in
                ScrollView { trackContent }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showsMatchReview, visibleTracks.contains(where: { $0.id == model.selectedWaveformSource }) {
                        ScrollView { matchReview.padding(8) }
                            .frame(maxHeight: max(80, min(260, trackViewportHeight * 0.4)))
                            .background(.bar)
                            .overlay(alignment: .top) { Divider() }
                            .accessibilityIdentifier("alignment.matchReview")
                    }
                }
                .onGeometryChange(for: Double.self) { $0.size.height } action: {
                    trackViewportHeight = $0
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { trackViewportFrame = $0 }
                .scrollIndicators(fillsSpace && trackMeasuredHeight <= trackViewportHeight + 0.5 ? .hidden : .automatic)
                .scrollPosition($trackScrollPosition)
                .onScrollGeometryChange(for: Double.self) { geometry in
                    max(0, geometry.contentOffset.y + geometry.contentInsets.top)
                } action: { _, offset in
                    if trackScrollPosition.isPositionedByUser { model.listening.workspace.trackScrollOffset = offset }
                }
                .task(id: visibleTracks.map(\.id)) {
                    guard !visibleTracks.isEmpty else { return }
                    trackScrollPosition.scrollTo(y: model.listening.workspace.trackScrollOffset)
                }
                .accessibilityLabel("Alignment workspace scroll area")
                .accessibilityValue(model.waveformMessage)
                .accessibilityIdentifier("ww.alignment.workspace")
                .task(id: model.requestedWaveformFocus) {
                    guard let focus = model.requestedWaveformFocus else { return }
                    await Task.yield()
                    guard !Task.isCancelled, model.requestedWaveformFocus == focus else { return }
                    if layout == .recorderGroup {
                        if let track = model.waveformTracks.first(where: { $0.id == focus.source }) {
                            proxy.scrollTo(track.group, anchor: .center)
                        }
                    } else {
                        proxy.scrollTo(Optional(focus.speaker), anchor: .center)
                    }
                    await Task.yield()
                    guard !Task.isCancelled, model.requestedWaveformFocus == focus else { return }
                    if layout != .overlay {
                        proxy.scrollTo(ScrollTarget.source(focus.source,
                            layout == .recorderGroup ? nil : focus.speaker), anchor: .center)
                    }
                    model.requestedWaveformFocus = nil
                }
        }
        .overlay(alignment: .topLeading) {
            let canvas = model.audioEditor.trackFrames.values.first ?? dropCanvasFrame
            let top = max(0, trackContentFrame.maxY - trackViewportFrame.minY)
            let height = max(0, trackViewportFrame.height - top)
            if workspaceState?.canEdit == true, processingOperation == nil,
               canvas.width > 0, height > 24 {
                Text("Drop local audio files to review placement on a new Audio Track.")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("ww.audioDrop.newTrack")
                    .frame(width: canvas.width, height: height)
                    .background(Color.primary.opacity(0.025))
                    .modifier(AudioTimelineFileDropTarget(importer: model.audioEditor.importer, state: workspaceState,
                        start: model.waveformStartSeconds, duration: model.waveformDurationSeconds,
                        projection: model.presentationTimeline, track: .newTrack))
                    .offset(x: canvas.minX - trackViewportFrame.minX, y: top)
            }
        }
        .modifier(TrackProcessingPresentation(operation: processingOperation, cancel: {
            TrackProcessingOperation.cancel(alignment: model, cleanup: cleanup)
        }))
        .background(alignment: .leading) {
            AudioTimelineScrollSurface(headerWidth: headerWidth + 48) { action, width in
                guard processingOperation == nil, dragSession == nil, model.pendingWaveformMove == nil else { return false }
                switch action {
                case .pan(let delta):
                    guard let start = AlignmentWaveformProjection.rulerPanStart(
                        from: model.waveformStartSeconds, translation: delta, width: width,
                        duration: model.waveformDurationSeconds, bounds: model.waveformViewingBounds
                    ) else { return false }
                    return model.previewWaveformViewport(
                        start: start, duration: model.waveformDurationSeconds)
                case .zoom(let magnification):
                    return model.zoomWaveformViewport(magnification: magnification)
                case .resize(let delta):
                    laneHeight = min(220, max(64, laneHeight + delta))
                    return true
                }
            }
            .frame(width: trackContentWidth > 0 ? trackContentWidth : nil)
        }
    }

    private var ungroupedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Ungrouped").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Add these recordings to a recorder group before aligning or playing them. These are source references, not timed waveforms; no audio is loaded for this section.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(model.ungroupedSources) { source in
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(source.displayNameHint, systemImage: "doc.waveform")
                            .lineLimit(2).truncationMode(.middle)
                        Text(model.ungroupedSpeakerLabel(for: source.id))
                            .font(.caption).foregroundStyle(.secondary)
                        Text("Ungrouped · Not timed · Not played")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(width: headerWidth, alignment: .leading)
                    VStack(spacing: 6) {
                        Text("Add to a group to show its waveform").font(.callout)
                        Menu {
                            ForEach(model.availableRecorderGroups) { group in
                                Button(group.name) { model.groupUngroupedSource(source.id, existing: group.id) }
                            }
                            if !model.availableRecorderGroups.isEmpty { Divider() }
                            Button("New Recorder Group…") { newGroupSource = source }
                        } label: {
                            Label("Add to Group", systemImage: "plus")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .disabled(!sourceEditingEnabled || model.isWorking)
                        .accessibilityLabel("Add \(source.displayNameHint) to Group")
                        .accessibilityIdentifier("alignment.ungrouped.add.\(source.id)")
                    }
                    .frame(maxWidth: .infinity, minHeight: 88)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(8)
                .background(.quaternary.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Ungrouped recording: \(source.displayNameHint)")
                .accessibilityIdentifier("alignment.ungrouped.source.\(source.id)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ungrouped recordings")
        .accessibilityIdentifier("alignment.ungrouped")
    }

    private var timelineChrome: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.isSourceTimePreview {
                Label("Original source time - not aligned. No timing is assumed or saved.", systemImage: "waveform")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("alignment.waveforms.sourceTime")
            }
            ruler
                .disabled(processingOperation != nil)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .frame(width: trackContentWidth > 0 ? trackContentWidth : nil, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Track controls")
        .accessibilityIdentifier("alignment.waveforms.controls")
    }

    private var recordings: some View {
        GroupBox("Recorder listening & position") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(groups, id: \.self) { group in
                    let tracks = model.waveformTracks.filter { $0.group == group }
                    HStack {
                        Label(
                            tracks.first?.groupName ?? "Recorder group", systemImage: model.recorderIcon(group).rawValue
                        )
                        listeningButtons(.recorder(group), name: tracks.first?.groupName ?? "Recorder")
                        positionLock(group)
                    }
                }
            }
        }
    }

    private func groupLane(_ group: RecorderGroupID) -> some View {
        let tracks = model.waveformTracks.filter { $0.group == group }
        return AudioTimelineTrackStack(fits: fillsSpace, spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    if !model.listening.collapsedRecorders.insert(group).inserted {
                        model.listening.collapsedRecorders.remove(group)
                    }
                } label: {
                    Label(
                        tracks.first?.groupName ?? "Recorder",
                        systemImage: model.listening.collapsedRecorders.contains(group)
                            ? "chevron.right" : "chevron.down"
                    )
                    .font(.callout.weight(.semibold)).lineLimit(1)
                }
                .buttonStyle(.plain)
                .accessibilityValue(model.listening.collapsedRecorders.contains(group) ? "Collapsed" : "Expanded")
                if headerComponents.contains(.images) {
                    Image(systemName: model.recorderIcon(group).rawValue).accessibilityHidden(true)
                }
                if headerComponents.contains(.listening) {
                    listeningButtons(.recorder(group), name: tracks.first?.groupName ?? "Recorder")
                }
                if headerComponents.contains(.timing) { positionLock(group) }
                Label("\(tracks.count) \(tracks.count == 1 ? "source" : "sources")", systemImage: "link")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Dragging a recording moves its whole recorder group. The reference recorder stays fixed.")
            }
            .contextMenu { headerCustomization }
            if !model.listening.collapsedRecorders.contains(group) {
                ForEach(tracks) { track in lane(track) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private var ruler: some View {
        AudioTimelineRuler(
            prefix: "alignment.waveforms", headerWidth: headerWidth,
            start: model.waveformStartSeconds, duration: model.waveformDurationSeconds,
            playhead: model.waveformPlayheadSeconds, bounds: model.waveformViewingBounds,
            seekBounds: -86_400...min(86_400, max(0, model.waveformNavigationEndSeconds)),
            maximumDuration: model.maximumWaveformDuration, isPlaying: model.canStopAudition,
            canNavigate: model.pendingWaveformMove == nil,
            markers: boundaryMarkers,
            cycleRange: model.listening.cycleRange, cycleEnabled: model.listening.cycleEnabled,
            changeCycle: { model.listening.setCycleRange($0) },
            createCycle: {
                cleanup?.selectedFillerID = nil
                cleanup?.selectedManualCutID = nil
                model.listening.setCycleRange($0, selecting: true)
                model.listening.cycleEnabled = true
            },
            previewSeek: { model.previewWaveformPlayhead(to: $0) },
            resumePlayback: { model.playTransport() },
            previewPan: { _ = model.previewWaveformWindow(start: $0) },
            setWindow: { model.waveformStartSeconds = $0; model.waveformDurationSeconds = $1 },
            commitWindow: {
                if model.waveformDurationSeconds <= 30 {
                    model.loadWaveforms(keepingSnapshot: true, preload: true)
                }
            }, isEdited: !model.cutTimeline.removals.isEmpty,
            coordinateLabel: model.listening.usesProductionMix ? primaryClock.title : "Source Audition Time",
            tickLabel: { time in
                guard let seconds = try? model.displayClockSeconds(at: time, clock: primaryClock) else { return "—" }
                return EpisodeTimeDisplay.format(seconds)
            }
        )
        .padding(.horizontal, 8)
        .frame(height: 68)
    }

    private var boundaryMarkers: [AudioTimelineMarker] {
        guard !model.isSourceTimePreview, let projection = model.audioEditor.production else { return [] }
        func marker(_ frame: Int64, id: String, title: String, color: Color, lane: Int, end: Bool) -> AudioTimelineMarker {
            .init(id: id, time: model.presentationTimeline.displayTime(forProgramTime: Double(frame) / 48_000),
                  title: title, color: color, lane: lane, isEnd: end)
        }
        var result: [AudioTimelineMarker] = []
        if let bounds = projection.episodeFrames {
            result += [marker(bounds.lowerBound, id: "episodeStart", title: "Episode Start", color: .accentColor, lane: 0, end: false),
                       marker(bounds.upperBound, id: "episodeEnd", title: "Episode End", color: .accentColor, lane: 0, end: true)]
        }
        if let bounds = projection.speakerProgramFrames {
            result += [marker(bounds.lowerBound, id: "in", title: "Speaker In", color: .orange, lane: 1, end: false),
                       marker(bounds.upperBound, id: "out", title: "Speaker Out", color: .orange, lane: 1, end: true)]
        }
        return result
    }

    private var excludedSpeech: some View {
        SpokenNoPlayOverlay(production: model.audioEditor.production,
            presentation: model.presentationTimeline, start: model.waveformStartSeconds,
            duration: model.waveformDurationSeconds, enabled: model.listening.usesProductionMix && !model.isSourceTimePreview)
    }

    private var overlay: some View {
        AudioTimelineTrackStack(fits: fillsSpace, spacing: 6) {
            ForEach(AlignmentWaveformProjection.speakerGroups(
                tracks: visibleTracks, speakerForSource: model.trackSpeakerID
            )) { speakerGroup in
                speakerOverlay(speakerGroup)
            }
            ForEach(visibleTracks) { track in
                transcriptStrip(for: track)
                if let error = model.waveformProjectionErrors[track.id] {
                    Label("\(track.name): \(error)", systemImage: "exclamationmark.triangle")
                }
            }
            Text("Overlay compares recordings per speaker. Select a recording beside its waveform, then drag to move its entire recorder group across all speakers; the reference stays fixed.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
    }

    private func speakerOverlay(_ speakerGroup: AlignmentWaveformSpeakerGroup) -> some View {
        let tracks = speakerGroup.tracks
        let speakerName = model.speakerName(speakerGroup.id)
        return AudioTimelineTrackRow(headerWidth: headerWidth) {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(speakerName.uppercased()) · \(tracks.count) \(tracks.count == 1 ? "SOURCE" : "SOURCES")")
                    .font(.caption2.weight(.semibold))
                if let speaker = speakerGroup.id {
                    HStack {
                        if headerComponents.contains(.images) {
                            SpeakerAvatarView(name: speakerName, appearance: model.speakerAppearance(speaker))
                        }
                        if headerComponents.contains(.listening) {
                            listeningButtons(.speaker(speaker), name: speakerName)
                        }
                    }
                }
                ForEach(tracks) { track in
                    let identity = model.trackIdentity(track.id)
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            model.selectWaveform(track)
                        } label: {
                            HStack(spacing: 5) {
                                Circle().fill(identity.color).frame(width: 9, height: 9)
                                Text(headerComponents.contains(.recordingNames) ? "\(track.groupName) · \(track.name)" : track.groupName)
                                    .lineLimit(1)
                            }
                            .font(.caption)
                            .fontWeight(model.selectedWaveformSource == track.id ? .semibold : .regular)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Select \(track.groupName) recording: \(track.name), \(identity.label)")
                        .accessibilityIdentifier("alignment.waveforms.select.\(track.id)")
                        HStack(spacing: 5) {
                            recordingListeningControls(for: track)
                            recordingSettings(for: track)
                        }
                        if headerComponents.contains(.assignments) {
                            Text(identity.label).wwFont(.caption).foregroundStyle(.secondary)
                        }
                        if headerComponents.contains(.timing) { inlineMatchControls(for: track) }
                    }
                    .contextMenu { recordingHeaderActions(for: track) }
                }
            }
        } content: {
            GeometryReader { geometry in
                ZStack {
                    Rectangle().fill(Color.primary.opacity(0.04))
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: geometry.size.height / 2))
                        path.addLine(to: CGPoint(x: geometry.size.width, y: geometry.size.height / 2))
                    }
                    .stroke(Color.secondary.opacity(0.4), lineWidth: 1)
                    ForEach(tracks) { track in
                        ForEach(model.waveformTileSlices(for: track.group)) { slice in
                            if model.waveformDurationSeconds <= 30,
                               slice.indices[track.id]?.isEmpty == false {
                                waveformDrawing(
                                    track: track, slice: slice,
                                    size: geometry.size, overlay: true
                                )
                            }
                        }
                    }
                    ForEach(tracks) { track in
                        if model.waveformDurationSeconds > 30
                            || !model.hasVisibleWaveformStrokes(for: track) {
                            cachedOverviewDrawing(track: track, size: geometry.size, overlay: true)
                        }
                        retainedWaveformDrawing(track: track, size: geometry.size)
                        proposedWaveformDrawing(track: track, size: geometry.size)
                    }
                    ForEach(tracks) { track in
                        anchorMarkers(for: track, size: geometry.size)
                    }
                    excludedSpeech
                    Rectangle().fill(Color.primary).frame(width: 1.5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .position(x: x(model.waveformPlayheadSeconds, width: geometry.size.width),
                                  y: geometry.size.height / 2)
                }
                .contentShape(Rectangle())
                .onTapGesture { point in
                    guard model.listening.effectiveTool.reviewDecision == nil,
                          model.listening.effectiveTool != .automation else { return }
                    waveformFocused = true
                    let time = model.waveformStartSeconds
                        + Double(point.x / geometry.size.width) * model.waveformDurationSeconds
                    if let track = tracks.first(where: { $0.id == model.selectedWaveformSource }),
                       pick(track, strokes: model.waveformInteractionStrokes(for: track.id), time: time) {
                        return
                    }
                    model.seekEnabledTracks(to: time)
                }
                .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { drag in
                        guard let track = tracks.first(where: { $0.id == model.selectedWaveformSource })
                            ?? (model.listening.effectiveTool == .select ? tracks.first : nil) else { return }
                        if model.listening.effectiveTool == .select { cleanup?.selectedSpeaker = speakerGroup.id }
                        dragGroup(
                            track,
                            strokes: model.listening.effectiveTool == .move && dragSession == nil
                                ? model.waveformInteractionStrokes(for: track.id) : [],
                            drag: drag, geometry: geometry
                        )
                    }
                    .onEnded { drag in finishGroupDrag(drag) })
                .onContinuousHover { phase in
                    switch phase {
                    case let .active(point):
                        let track = tracks.first { $0.id == model.selectedWaveformSource }
                        updateHandHover(track.map { canGrab($0, at: point.x, width: geometry.size.width) } ?? false)
                    case .ended:
                        updateHandHover(false)
                    }
                }
            }
            .frame(height: max(laneHeight + 50, CGFloat(tracks.count * 30 + 40)))
            .clipped()
            .overlay {
                if let cleanup, let speaker = speakerGroup.id, !model.isSourceTimePreview {
                    SpeakerMuteMarkers(model: cleanup, speaker: speaker) {
                        if let track = tracks.first(where: { $0.id == activeSourceID }) ?? tracks.first {
                            model.selectWaveform(track)
                        }
                    }
                }
            }
            .overlay {
                if let cleanup {
                    ForEach(cleanup.plan?.lanes.filter { lane in tracks.contains { $0.id == lane.primary.sourceID } } ?? []) { lane in
                        FillerTimingOverlay(model: cleanup, reviews: cleanup.visibleFillers(for: lane))
                    }
                }
            }
            .overlay {
                if cleanup?.selectedFiller == nil,
                   tracks.contains(where: { $0.id == activeSourceID }) {
                    selectionOverlay
                } else {
                    extendedSelectionRails
                }
            }
            .overlay(alignment: .topLeading) {
                if tracks.contains(where: { $0.group == dragSession?.group }) { dragPreview }
            }
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3))
                .allowsHitTesting(false).accessibilityHidden(true))
            .modifier(fileDropTarget())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(speakerName), \(tracks.count) \(tracks.count == 1 ? "track" : "tracks") overlaid")
            .accessibilityHint("Select a recording and unlock its position before using the Move recorder tool. Solo and Mute do not hide waveforms.")
            .accessibilityIdentifier("alignment.waveforms.overlay.\(speakerGroup.id.map { "\($0)" } ?? "unknown")")
            .anchorPreference(key: AudioTimelineToolbarAnchor.self, value: .bounds) {
                hasActiveSelection(in: tracks) ? $0 : nil
            }
        }
        .zIndex(hasActiveSelection(in: tracks) ? 1 : 0)
    }

    private func speakerLanes(_ speakerGroup: AlignmentWaveformSpeakerGroup) -> some View {
        AudioTimelineTrackStack(fits: fillsSpace, spacing: 8) {
            if layout != .speakersOnly {
                HStack {
                    if let speaker = speakerGroup.id, headerComponents.contains(.images) {
                        SpeakerAvatarView(name: model.speakerName(speaker), appearance: model.speakerAppearance(speaker))
                    }
                    Text(model.speakerName(speakerGroup.id))
                        .wwFont(.callout).fontWeight(.semibold)
                        .accessibilityIdentifier("alignment.waveforms.speakerHeading.\(speakerGroup.id.map { "\($0)" } ?? "unknown")")
                    if let speaker = speakerGroup.id, headerComponents.contains(.listening) {
                        listeningButtons(.speaker(speaker), name: model.speakerName(speaker))
                    }
                }
                .contextMenu { headerCustomization }
            }
            ForEach(speakerGroup.tracks) { track in
                lane(track, speaker: layout == .speakersOnly ? speakerGroup.id : nil)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func lane(_ track: AlignmentWaveformTrack, speaker: SpeakerID? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            laneContent(track, speaker: speaker)
            transcriptStrip(for: track, speaker: speaker)
        }
        .zIndex(hasActiveSelection(in: [track]) ? 1 : 0)
        .id(ScrollTarget.source(track.id, speaker))
        #if DEBUG
        .onAppear { trackVisibilityChanged?(track.id, true) }
        .onDisappear { trackVisibilityChanged?(track.id, false) }
        #endif
    }

    private func hasActiveSelection(in tracks: [AlignmentWaveformTrack], speaker: SpeakerID? = nil) -> Bool {
        guard model.listening.selection != nil || cleanup?.selectedManualCut != nil else { return false }
        if let review = cleanup?.selectedFiller {
            return (speaker == nil || speaker == review.speaker)
                && tracks.contains { $0.id == review.primary.sourceID }
        }
        if let speaker {
            let groups = model.primaryWaveformGroups.filter { $0.tracks.contains { $0.id == activeSourceID } }
            let activeSpeaker = groups.first { $0.id == cleanup?.selectedSpeaker }?.id ?? groups.first?.id
            guard speaker == activeSpeaker else { return false }
        }
        return tracks.contains { $0.id == activeSourceID }
    }

    private func laneContent(_ track: AlignmentWaveformTrack, speaker: SpeakerID? = nil) -> some View {
        let identity = model.trackIdentity(track.id)
        return AudioTimelineTrackRow(headerWidth: headerWidth) {
            VStack(alignment: .leading, spacing: 5) {
                if layout == .speakersOnly {
                    HStack(spacing: 6) {
                        if let speaker, headerComponents.contains(.images) {
                            SpeakerAvatarView(name: model.speakerName(speaker), appearance: model.speakerAppearance(speaker))
                        }
                        Text(model.speakerName(speaker))
                            .wwFont(.callout).fontWeight(.semibold)
                            .lineLimit(2)
                            .accessibilityIdentifier("alignment.waveforms.speakerHeading.\(speaker.map { "\($0)" } ?? "unknown")")
                    }
                    if let speaker, headerComponents.contains(.listening) {
                        listeningButtons(.speaker(speaker), name: model.speakerName(speaker))
                    }
                }
                if headerComponents.contains(.recordingNames) {
                    HStack(spacing: 5) {
                        Circle().fill(identity.color).frame(width: 10, height: 10)
                            .accessibilityHidden(true)
                        Button(track.name) { model.selectWaveform(track) }
                            .buttonStyle(.plain)
                            .wwFont(.callout)
                            .fontWeight(model.selectedWaveformSource == track.id ? .semibold : .regular)
                            .lineLimit(2)
                            .accessibilityLabel("Select \(track.groupName) recording: \(track.name), \(identity.label)")
                            .accessibilityIdentifier("alignment.waveforms.select.\(track.id)")
                    }
                }
                if layout != .speakersOnly {
                    recordingListeningControls(for: track)
                }
                if layout == .speaker, headerComponents.contains(.timing) {
                    HStack {
                        Label(track.groupName, systemImage: model.recorderIcon(track.group).rawValue)
                        positionLock(track.group)
                    }.wwFont(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 5) {
                    recordingSettings(for: track)
                    if headerComponents.contains(.assignments) {
                        Text(identity.label).wwFont(.caption).foregroundStyle(.secondary)
                    }
                }
                if !model.trackEnabled(track.id) {
                    Label("Not heard (Solo/Mute)", systemImage: "speaker.slash")
                        .wwFont(.caption).foregroundStyle(.secondary)
                }
                if headerComponents.contains(.timing) { inlineMatchControls(for: track) }
                if !model.sourceHasAcceptedTiming(track.id) {
                    Label("Not aligned · Solo to listen", systemImage: "waveform")
                        .font(.caption).foregroundStyle(.secondary)
                        .help("Solo this recording, then Play to audition its original source time without accepting alignment.")
                        .accessibilityIdentifier("alignment.waveforms.state.\(track.id)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contextMenu { recordingHeaderActions(for: track) }
            .background {
                Button {
                    model.selectWaveform(track)
                } label: {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Select \(track.name)")
                .accessibilityHidden(true)
                .help("Select this recording to inspect its details.")
            }
        } content: {
            if hasWaveformSamples(track) {
                GeometryReader { geometry in
                    let slices = model.waveformTileSlices(for: track.group)
                    ZStack {
                        Rectangle().fill(identity.color.opacity(0.04))
                        Path { path in
                            path.move(to: CGPoint(x: 0, y: geometry.size.height / 2))
                            path.addLine(to: CGPoint(x: geometry.size.width, y: geometry.size.height / 2))
                        }.stroke(Color.secondary.opacity(0.4), lineWidth: 1)
                        ForEach(slices) { slice in
                            if model.waveformDurationSeconds <= 30,
                               slice.indices[track.id]?.isEmpty == false {
                                waveformDrawing(
                                    track: track, slice: slice,
                                    size: geometry.size, overlay: false
                                )
                            }
                        }
                        if model.waveformDurationSeconds > 30
                            || !model.hasVisibleWaveformStrokes(for: track) {
                            cachedOverviewDrawing(track: track, size: geometry.size, overlay: false)
                        }
                        retainedWaveformDrawing(track: track, size: geometry.size)
                        proposedWaveformDrawing(track: track, size: geometry.size)
                        anchorMarkers(for: track, size: geometry.size)
                        excludedSpeech
                        Rectangle().fill(Color.primary).frame(width: 1.5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .position(x: x(model.waveformPlayheadSeconds, width: geometry.size.width), y: geometry.size.height / 2)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { point in
                        guard model.listening.effectiveTool.reviewDecision == nil,
                              model.listening.effectiveTool != .automation else { return }
                        waveformFocused = true
                        pick(track, strokes: model.waveformInteractionStrokes(for: track.id), time: model.waveformStartSeconds
                             + Double(point.x / geometry.size.width) * model.waveformDurationSeconds)
                    }
                    .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                        .onChanged { drag in
                            if model.listening.effectiveTool == .select {
                                cleanup?.selectedSpeaker = muteSpeaker(for: track, explicit: speaker)
                            }
                            dragGroup(
                                track,
                                strokes: model.listening.effectiveTool == .move && dragSession == nil
                                    ? model.waveformInteractionStrokes(for: track.id) : [],
                                drag: drag, geometry: geometry
                            )
                        }
                        .onEnded { drag in finishGroupDrag(drag) })
                    .onContinuousHover { phase in
                        switch phase {
                        case let .active(point):
                            updateHandHover(canGrab(track, at: point.x, width: geometry.size.width))
                        case .ended:
                            updateHandHover(false)
                        }
                    }
                }
                .frame(height: laneHeight)
                .clipped()
                .overlay {
                    if let cleanup, let speaker = muteSpeaker(for: track, explicit: speaker), !model.isSourceTimePreview {
                        SpeakerMuteMarkers(model: cleanup, speaker: speaker) { model.selectWaveform(track) }
                    }
                }
                .overlay {
                    if let cleanup {
                        ForEach(cleanup.plan?.lanes.filter {
                            $0.primary.sourceID == track.id && (speaker == nil || $0.speaker == speaker)
                        } ?? []) { lane in
                            FillerTimingOverlay(model: cleanup, reviews: cleanup.visibleFillers(for: lane))
                        }
                    }
                }
                .overlay {
                    if cleanup?.selectedFiller == nil,
                       track.id == activeSourceID {
                        selectionOverlay
                    } else {
                        extendedSelectionRails
                    }
                }
                .overlay(alignment: .topLeading) {
                    if dragSession?.group == track.group { dragPreview }
                }
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .stroke(model.selectedWaveformSource == track.id ? Color.accentColor : Color.secondary.opacity(0.3))
                    .allowsHitTesting(false).accessibilityHidden(true))
                .modifier(fileDropTarget())
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(track.groupName), \(track.name), audio waveform. \(model.waveformMeasuredBinCount(for: track.id)) measured amplitude bins."
                    + (model.selectedWaveformSource == track.id
                       ? " Stored offset \(model.numericEditorDefaults.offsetMilliseconds) milliseconds in the selected recording segment."
                       : ""))
                .accessibilityIdentifier("alignment.waveforms.track.\(track.id)")
                .accessibilityAction { model.selectWaveform(track) }
                .anchorPreference(key: AudioTimelineToolbarAnchor.self, value: .bounds) {
                    hasActiveSelection(in: [track], speaker: speaker) ? $0 : nil
                }
            } else if let error = model.waveformProjectionErrors[track.id] {
                Text("Cannot place this waveform: \(error)")
            } else {
                Color.primary.opacity(0.02)
                    .frame(height: 34)
                    .overlay(alignment: .leading) {
                        Text(model.isLoadingOverview ? model.waveformOverviewMessage
                            : model.isLoadingWaveforms ? "Loading measured waveform…"
                            : "No measured audio in this window")
                            .font(.caption).foregroundStyle(.secondary)
            }
            }
        }
    }

    private func listeningButtons(_ scope: EpisodePlaybackScope, name: String) -> some View {
        AudioTimelineListeningButtons(listening: model.listening, scope: scope, name: name,
                                      changed: { model.refreshListeningGains() })
    }

    @ViewBuilder
    private func recordingListeningControls(for track: AlignmentWaveformTrack) -> some View {
        if headerComponents.contains(.listening) {
            HStack(spacing: 6) {
                Text("Recording").wwFont(.caption).foregroundStyle(.secondary)
                listeningButtons(.source(track.id), name: track.name)
            }
        }
    }

    private var headerCustomization: some View {
        Menu("Track Header Components") {
            ForEach(ControlBarConfiguration.HeaderComponent.available(in: layout), id: \.self) { component in
                Toggle(component.title, isOn: Binding(
                    get: { headerComponents.contains(component) },
                    set: { settings.controlBar.setHeaderComponent(component, shown: $0, in: layout) }
                ))
            }
            Divider()
            Button("Restore This View's Header") {
                settings.controlBar.trackHeaders.removeValue(forKey: layout.rawValue)
            }
        }
    }

    @ViewBuilder
    private func recordingHeaderActions(for track: AlignmentWaveformTrack) -> some View {
        Button("Recording Details") {
            model.selectWaveform(track)
            showInspector()
        }
        if layout == .speakersOnly {
            Toggle("Solo Recording", isOn: Binding(
                get: { model.listening.playback.soloed.contains(.source(track.id)) },
                set: {
                    model.listening.playback.setSoloed($0, scope: .source(track.id))
                    model.refreshListeningGains()
                }
            ))
            Toggle("Mute Recording", isOn: Binding(
                get: { model.listening.playback.muted.contains(.source(track.id)) },
                set: {
                    model.listening.playback.setMuted($0, scope: .source(track.id))
                    model.refreshListeningGains()
                }
            ))
            if let workspaceState {
                Button("Show Alignment") {
                    model.selectWaveform(track)
                    workspaceState.openWorkspace(.alignment)
                }
            }
        }
        Divider()
        headerCustomization
    }

    @ViewBuilder private var extendedSelectionRails: some View {
        if let range = model.listening.extendedSelection, !model.isSourceTimePreview,
           cleanup?.selectedFiller == nil, cleanup?.selectedManualCut == nil, cleanup?.selectedSpeakerMute == nil {
            AudioTimelineSelectionRails(range: range, start: model.waveformStartSeconds,
                                        duration: model.waveformDurationSeconds)
        }
    }

    private var selectionOverlay: some View {
        AudioTimelineSelectionOverlay(listening: model.listening,
            start: model.waveformStartSeconds, duration: model.waveformDurationSeconds,
            editingBounds: cleanup?.selectedFiller == nil && cleanup?.selectedManualCut == nil
                && cleanup?.selectedSpeakerMute == nil ? model.waveformViewingBounds : nil)
    }

    private var floatingToolbar: AudioTimelineFloatingToolbar {
        AudioTimelineFloatingToolbar(listening: model.listening,
            start: model.waveformStartSeconds, duration: model.waveformDurationSeconds,
            play: { context in
                if let cleanup, cleanup.listening === model.listening {
                    cleanup.playSelectedRange(context: context)
                } else {
                    model.playSelection(context: context)
                }
            }, cleanup: cleanup, muteSpeaker: muteSpeaker, isBlocked: processingOperation != nil)
    }

    private var muteSpeaker: SpeakerID? {
        guard !model.isSourceTimePreview, let source = activeSourceID,
              model.sourceHasAcceptedTiming(source),
              let episode = model.audioEditor.episode else { return nil }
        let references = episode.references(to: source)
        if let selected = cleanup?.selectedSpeaker, references.contains(where: { $0.speakerID == selected }) {
            return selected
        }
        guard let track = model.waveformTracks.first(where: { $0.id == source }) else { return nil }
        return muteSpeaker(for: track, explicit: nil)
    }

    private func muteSpeaker(for track: AlignmentWaveformTrack, explicit: SpeakerID?) -> SpeakerID? {
        if let explicit { return explicit }
        let speakers = Set((model.audioEditor.episode?.references(to: track.id) ?? []).filter {
            $0.channel.resolvedChannel(channelCount: track.envelope.channelCount) == track.decodedChannel
        }.map(\.speakerID))
        return speakers.count == 1 ? speakers.first : nil
    }

    @ViewBuilder
    private func transcriptStrip(for track: AlignmentWaveformTrack, speaker: SpeakerID? = nil) -> some View {
        if let cleanup {
            TranscriptStrip(model: model, cleanup: cleanup, track: track, speaker: speaker,
                headerWidth: headerWidth, compactHeader: layout == .speakersOnly, showTranscript: showTranscript)
        }
    }

    private struct TranscriptStrip: View {
        @Bindable var model: EpisodeAlignmentModel
        @Bindable var cleanup: EpisodeCleanupModel
        let track: AlignmentWaveformTrack
        let speaker: SpeakerID?
        let headerWidth: CGFloat
        let compactHeader: Bool
        let showTranscript: () -> Void

        var body: some View {
            ForEach(cleanup.plan?.lanes.filter {
                $0.primary.sourceID == track.id && (speaker == nil || $0.speaker == speaker)
            } ?? []) { lane in
                if let transcript = cleanup.transcript(for: lane) {
                    AudioTimelineTrackRow(headerWidth: headerWidth) {
                        Button(compactHeader ? "Transcript" : lane.name, systemImage: "text.bubble") {
                            cleanup.selectedSpeaker = lane.speaker
                            showTranscript()
                        }.buttonStyle(.plain).font(.caption)
                        .accessibilityLabel("Review \(lane.name) transcript")
                    } content: {
                        AudioTimelineWords(words: transcript.words, start: model.waveformStartSeconds,
                            duration: model.waveformDurationSeconds, selectedWord: cleanup.selectedWord?.id,
                            select: {
                                model.selectWaveform(track)
                                cleanup.select($0, speaker: lane.speaker)
                                showTranscript()
                            },
                            zoom: { model.seekEnabledTracks(to: $0) },
                            uncertainWordIDs: cleanup.uncertainWordIDs(for: lane), cuts: model.cutTimeline,
                            projection: model.presentationTimeline,
                            selectUnit: { words in
                                model.selectWaveform(track)
                                cleanup.select(words, speaker: lane.speaker)
                                showTranscript()
                            })
                    }
                }
            }
        }
    }

    private func positionLock(_ group: RecorderGroupID) -> some View {
        Button {
            model.setPositionLocked(!model.positionIsLocked(group), group: group)
        } label: {
            Image(systemName: group == model.referenceGroup ? "pin.fill"
                  : model.positionIsLocked(group) ? "lock.fill" : "lock.open")
        }
        .buttonStyle(.plain)
        .disabled(model.isWorking || group == model.referenceGroup || model.manualTimingBlockReason(for: group) != nil)
        .accessibilityLabel(group == model.referenceGroup ? "Fixed alignment reference" : "Lock position")
        .accessibilityValue(model.positionIsLocked(group) ? "Locked" : "Unlocked")
        .accessibilityIdentifier("alignment.waveforms.positionLock.\(group)")
        .help(model.manualTimingBlockReason(for: group)
            ?? "Lock manual positions when finished. Automatic positions require deliberate unlocking; the reference stays fixed.")
    }

    private func recordingSettings(for track: AlignmentWaveformTrack) -> some View {
        Button("Recording settings", systemImage: "slider.horizontal.3") {
            model.selectWaveform(track)
            showInspector()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("Assign a speaker or channel and adjust timing in Inspector.")
        .accessibilityLabel("Recording settings for \(track.name)")
        .accessibilityIdentifier("alignment.waveforms.settings.\(track.id)")
    }

    private func inlineMatchControls(for track: AlignmentWaveformTrack) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let status = model.timingReferenceSelection.status(for: track.group) {
                Label(status, systemImage: model.timingReferenceSelection.currentGroup == track.group ? "pin.fill" : "flag.fill")
                    .font(.caption)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(status)
                    .accessibilityIdentifier("alignment.waveforms.referenceStatus.\(track.id)")
            }
            let options = model.matchOptions(for: track)
            if options.count == 1, let option = options.first {
                Button(model.isWorking && model.selectedWaveformSource == track.id ? "Analyzing…" : "Quick Match…") {
                    model.align(track, with: option, quickMatch: true)
                }
                .disabled(model.isWorking)
                .help("Find an early match at original speed. \(model.speakerMatchDescription(option))")
                .accessibilityLabel("Quick Match \(track.name) using \(model.speakerName(option.speaker))")
                .accessibilityIdentifier("alignment.waveforms.align.\(track.id)")
            } else if options.count > 1 {
                Menu("Quick Match…") {
                    ForEach(options, id: \.self) { option in
                        Button("\(model.speakerName(option.speaker)): \(model.speakerMatchDescription(option))") {
                            model.align(track, with: option, quickMatch: true)
                        }
                    }
                }
                .disabled(model.isWorking)
                .accessibilityLabel("Choose a speaker match for \(track.name)")
                .accessibilityIdentifier("alignment.waveforms.align.\(track.id)")
            } else if model.timingReferenceSelection.currentGroup != track.group {
                Text(model.hasAcceptedRevision && model.waveformMap == nil
                     ? "Timing unavailable"
                     : model.trackSpeakerID(track.id) == nil
                         ? (model.availableSpeakers.isEmpty
                             ? "Create a speaker in Setup"
                             : "Assign a speaker in Inspector")
                         : model.statedChannel(for: track.id) == nil
                             ? "Choose a channel in Inspector"
                             : "No timed speaker match")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("alignment.waveforms.noMatch.\(track.id)")
            }
            if !options.isEmpty, model.selectedWaveformSource == track.id {
                Menu("Deeper Review…") {
                    ForEach(options, id: \.self) { option in
                        let match = "\(model.speakerName(option.speaker)): \(model.speakerMatchDescription(option))"
                        Menu(match) {
                            Button("Review Offset and Steady Drift") { model.align(track, with: option) }
                            Button("Find Offset with Adaptive Analysis") { model.analyzeAdaptively(track, with: option, offsetOnly: true) }
                            Button("Review Adaptive Timing for This File") { model.analyzeAdaptively(track, with: option) }
                        }
                    }
                }
                .disabled(model.isWorking)
                .help("Search farther for a single offset and rate, or measure changing delay for this file. Nothing is applied automatically.")
                .accessibilityIdentifier("alignment.waveforms.adaptive.\(track.id)")
            }
        }
    }

    @ViewBuilder
    private func anchorMarkers(for track: AlignmentWaveformTrack, size: CGSize) -> some View {
        if let correction = model.adaptiveCorrection(for: track.id) {
            AcceptedAdaptiveTimingMarkers(segments: correction.segments, start: model.waveformStartSeconds,
                duration: model.waveformDurationSeconds, size: size, projection: model.presentationTimeline)
                .equatable()
        }
        if showProposedAlignment, !model.reviewsAdaptiveOffset, let record = model.currentAdaptiveAnalysis {
            ForEach(AlignmentWaveformProjection.adaptiveMarkers(
                track: track, record: record, includeEstimated: true)) { marker in
                let position = x(model.presentationTimeline.editedTime(forAlignedTime: marker.alignedSeconds), width: size.width)
                if (0...size.width).contains(position) {
                    let style = Self.adaptiveMarkerStyle(marker.kind, accepted: false)
                    Image(systemName: style.symbol)
                        .foregroundStyle(style.color).font(.caption)
                        .position(x: position, y: 12)
                        .help("Proposed \(style.label) at source \(AlignmentPresentation.formatTime(marker.sourceSeconds)): \(AlignmentPresentation.offsetLabel(marker.adjustmentMilliseconds)). Preview only, not applied or played.")
                        .accessibilityLabel("Proposed \(style.label), not applied")
                }
            }
        }
        ForEach(model.waveformReferenceMarkers.filter { $0.source == track.id }) { marker in
            let position = x(model.presentationTimeline.editedTime(forAlignedTime: marker.alignedSeconds), width: size.width)
            if (0...size.width).contains(position) {
                Rectangle().fill(Color.orange).frame(width: 2, height: size.height)
                    .position(x: position, y: size.height / 2)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        ForEach(model.acceptedAnchorRows(for: track)) { anchor in
            let position = x(model.presentationTimeline.editedTime(forAlignedTime: anchor.alignedSeconds), width: size.width)
            if (0...size.width).contains(position) {
                Rectangle().fill(Color.orange).frame(width: 2, height: size.height)
                    .position(x: position, y: size.height / 2)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        if model.selectedWaveformSource == track.id {
            ForEach(model.waveformDraftAnchors, id: \.sourceSeconds) { anchor in
                let time = model.sourceHasAcceptedTiming(track.id)
                    ? anchor.alignedSeconds : anchor.sourceSeconds
                let position = x(model.presentationTimeline.editedTime(forAlignedTime: time), width: size.width)
                if (0...size.width).contains(position) {
                    Rectangle().fill(Color.green).frame(width: 2, height: size.height)
                        .position(x: position, y: size.height / 2)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
    }

    static func adaptiveMarkerStyle(
        _ kind: SourceTimingSegment.Kind?, accepted: Bool
    ) -> (symbol: String, color: Color, label: String) {
        switch kind {
        case .quietTransition?: return ("waveform.path", .orange, "quiet-only timing inferred between speech anchors")
        case .anchorGuided?: return ("point.3.connected.trianglepath.dotted", .green, "anchor-guided short acoustic match")
        case .estimated?: return ("questionmark.diamond", .purple, "estimated timing, not acoustically verified")
        case nil: return (accepted ? "clock.badge.checkmark" : "clock.arrow.2.circlepath",
                          accepted ? .blue : .teal, "independently measured timing")
        }
    }

    private var showsMatchReview: Bool {
        model.isAnalyzingSpeakerMatch || model.currentAdaptiveAnalysis != nil
            || model.selectedWaveformSource.flatMap { model.adaptiveCorrection(for: $0) } != nil
            || model.selectedAnalysis != nil || model.selectedAnalysisState != nil || model.lastError != nil
            || (model.staleAcceptedTiming && model.hasAcceptedRevision)
    }

    private var matchReview: some View {
        GroupBox(model.reviewsAdaptiveOffset && (model.isAnalyzingAdaptively || model.currentAdaptiveAnalysis != nil)
                 ? "Adaptive analysis · offset only"
                 : model.currentAdaptiveAnalysis == nil && !model.isAnalyzingAdaptively
                 && model.selectedWaveformSource.flatMap { model.adaptiveCorrection(for: $0) } == nil
                 ? "Automatic alignment · review before applying" : "Adaptive audio timing · review before applying") {
            VStack(alignment: .leading, spacing: 8) {
                if let pair = model.selectedMatchOption {
                    Text(model.speakerMatchDescription(pair, fileLocal: model.currentAdaptiveAnalysis != nil))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("alignment.auto.pairSummary")
                }
                if model.isAnalyzingAdaptively {
                    ProgressView(value: model.adaptiveProgress)
                        .accessibilityLabel("Adaptive analysis progress")
                    Text(model.message).font(.caption).foregroundStyle(.secondary)
                    Button("Cancel adaptive review") { model.cancelAdaptiveAnalysis() }
                        .accessibilityIdentifier("alignment.adaptive.cancel")
                } else if model.isAnalyzingSpeakerMatch {
                    ProgressView(model.message)
                        .controlSize(.small)
                    Button("Cancel Analysis") { model.cancelAdaptiveAnalysis() }
                } else if let review = model.currentAdaptiveOffsetReview {
                    switch review {
                    case let .proposed(offset, deviation, _):
                        Toggle("Show proposed offset", isOn: Binding(
                            get: { showProposedAlignment }, set: { showProposedAlignment = $0 }))
                            .toggleStyle(.checkbox)
                        Text("\(AlignmentPresentation.offsetLabel(offset * 1000)) at original speed. Measured placements differ from this offset by up to \(deviation.formatted(.number.precision(.fractionLength(1)))) ms. Unmeasured audio was not verified.")
                            .font(.caption)
                        Text("This moves the recorder segment as a unit. It does not apply any variable timing or change the original recording.")
                            .font(.caption)
                        Button("Apply Offset Only") { model.applyAdaptiveOffset() }
                            .disabled(model.isWorking)
                            .accessibilityIdentifier("alignment.adaptive.applyOffset")
                    case let .inconsistent(spread):
                        Label("Measured passages need offsets \(spread.formatted(.number.precision(.fractionLength(1)))) ms apart. A single offset was not proposed.", systemImage: "exclamationmark.triangle")
                    case .insufficientEvidence:
                        Label("Not enough independently measured audio to propose one offset.", systemImage: "exclamationmark.triangle")
                    }
                    Button("Review Adaptive Timing for This File") { model.reviewDeeper(adaptive: true) }
                        .disabled(model.isWorking)
                } else if let adaptive = model.currentAdaptiveAnalysis {
                    Toggle("Show proposed adaptive timing", isOn: Binding(
                        get: { showProposedAlignment }, set: { showProposedAlignment = $0 }))
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("alignment.adaptive.showGhost")
                    Text("\(adaptive.timing.regions.count) independently measured runs; \(String(format: "%.1f", adaptive.timing.supportedSeconds)) s of \(String(format: "%.1f", adaptive.timing.measuredEnd - adaptive.timing.measuredStart)) s overlap. \(adaptive.timing.usableWindows)/\(adaptive.timing.attemptedWindows) original windows passed the local quality gate.")
                        .font(.caption)
                        .accessibilityIdentifier("alignment.adaptive.coverage")
                    if let quiet = adaptive.timing.quietTransitions, !quiet.isEmpty {
                        Text("\(quiet.count) quiet-only transitions; \(String(format: "%.1f", adaptive.timing.quietSeconds)) s additional low-energy audio. Orange waveform icons mark timing inferred between speech anchors, not extra speech matches. Every target channel and the reference were checked.")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("alignment.adaptive.quietCoverage")
                    }
                    if let recovery = adaptive.timing.anchoredRecovery {
                        Text("\(recovery.regions.count) anchor-guided short matches; \(String(format: "%.1f", recovery.supportedSeconds)) s additional acoustic support. Green markers identify fresh half- and quarter-second checks guided by nearby independent anchors, not independent clock measurements.")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("alignment.adaptive.guidedCoverage")
                    }
                    switch adaptive.audioPreservation {
                    case let .success(intervals):
                        let estimated = intervals.filter { $0.kind == .estimated }
                        Text("\(String(format: "%.1f", estimated.reduce(0) { $0 + $1.sourceEnd - $1.sourceStart })) s of unmatched audio is retained using estimated timing. Purple question marks identify interpolation in gaps and extrapolation at the ends, not acoustically verified alignment; speech may still be out of sync.")
                            .font(.caption).foregroundStyle(.secondary)
                    case let .failure(error):
                        Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.red)
                    }
                    Text("Dashed waveforms preview placement; icons distinguish independent measurements, anchor-guided matches, quiet transitions and estimated timing. All source audio is retained.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Preview only until accepted. All channels of this file share one pitch-preserving curve. Unmatched audio is not muted. Originals and other files remain unchanged.")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("alignment.adaptive.previewOnly")
                    Button("Accept file timing and retain all audio…") { confirmingAdaptiveAcceptance = true }
                        .disabled(model.isWorking || adaptive.timing.regions.isEmpty || adaptive.audioPreservationError != nil)
                        .accessibilityIdentifier("alignment.adaptive.accept")
                    if let refusal = adaptive.refusal {
                        Label(refusal, systemImage: "exclamationmark.triangle")
                    }
                    DisclosureGroup("Local timing details") {
                        ForEach(Array(adaptive.timing.regions.enumerated()), id: \.offset) { _, region in
                            Text("\(AlignmentPresentation.formatTime(region.sourceStart))–\(AlignmentPresentation.formatTime(region.sourceEnd)): \(AlignmentPresentation.offsetLabel(region.offsetSeconds * 1000)); \(AlignmentPresentation.rateLabel((region.rateRatio - 1) * 1e6)); \(region.measurements) measurements, maximum residual \(String(format: "%.3f", region.maximumResidualMilliseconds)) ms.")
                                .font(.caption).monospacedDigit()
                        }
                        ForEach(Array((adaptive.timing.quietTransitions ?? []).enumerated()), id: \.offset) { _, region in
                            Text("\(AlignmentPresentation.formatTime(region.sourceStart))–\(AlignmentPresentation.formatTime(region.sourceEnd)): quiet-only transition, \(String(format: "%+.3f", (region.rateRatio - 1) * 100))% rate adjustment; not a speech timing measurement.")
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                        ForEach(Array((adaptive.timing.anchoredRecovery?.regions ?? []).enumerated()), id: \.offset) { _, region in
                            Text("\(AlignmentPresentation.formatTime(region.sourceStart))–\(AlignmentPresentation.formatTime(region.sourceEnd)): anchor-guided acoustic support from \(region.observations.count) fresh checks; not independent clock proof.")
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                } else if let source = model.selectedWaveformSource, let correction = model.adaptiveCorrection(for: source) {
                    Label("Adaptive timing accepted · pitch preserved", systemImage: "clock.badge.checkmark")
                        .accessibilityIdentifier("alignment.adaptive.applied")
                    Text("\(correction.segments.filter { $0.kind == nil }.count) independent measured runs; \(correction.segments.filter { $0.kind == .anchorGuided }.count) green anchor-guided matches; \(correction.segments.filter { $0.kind == .quietTransition }.count) orange quiet transitions; \(correction.segments.filter { $0.kind == .estimated }.count) purple estimated intervals, not verified alignment. \(correction.retainsAllAudio ? "All source audio is retained." : "This older correction mutes unmatched audio.") Remove this file correction before editing recorder-group timing.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !correction.retainsAllAudio {
                        Button("Restore unmatched audio…") { confirmingAdaptiveRestoration = true }
                            .disabled(model.isWorking)
                            .accessibilityIdentifier("alignment.adaptive.restoreAudio")
                        Text("Restores gaps and ends using labeled estimates. Steep joins may widen the estimated transition into neighboring audio; timing outside those transitions stays unchanged. No reanalysis is required.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Remove adaptive file timing") { model.saveAdaptiveCorrection(removing: source) }
                        .disabled(model.isWorking)
                        .accessibilityIdentifier("alignment.adaptive.remove")
                } else if let analysis = model.selectedAnalysis {
                    if analysis.automaticAttempts != nil || analysis.fingerprintSeconds != nil {
                        Text(AlignmentPresentation.automaticMethod(
                            fingerprintSeconds: analysis.fingerprintSeconds, refinementRatePPM: analysis.refinementRatePPM
                        ))
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("alignment.auto.method")
                        if analysis.automaticAttempts != nil {
                            Text(AlignmentPresentation.automaticEvidence(analysis))
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("alignment.auto.coverage")
                        }
                    }
                    if let proposal = analysis.proposal {
                        Toggle("Show proposed alignment", isOn: Binding(
                            get: { showProposedAlignment }, set: { showProposedAlignment = $0 }))
                            .toggleStyle(.checkbox)
                            .disabled(!model.canAcceptProposal)
                            .help("Dashed teal waveforms preview the proposed measured interval. Saved timing and playback do not change.")
                            .accessibilityIdentifier("alignment.auto.showGhost")
                        Text("Dashed teal is the proposal; solid waveforms keep their current timing. Preview only, not played.")
                            .font(.caption).foregroundStyle(.secondary)
                        if !analysis.isQuickMatch {
                            Picker("Timing to apply", selection: $model.reviewSteadyDrift) {
                                Text("Offset only (original speed)").tag(false)
                                Text("Steady drift correction").tag(true)
                            }
                            .pickerStyle(.menu)
                        }
                        Text("Proposed for \(model.selectedRow?.groupName ?? "selected recorder"): \(AlignmentPresentation.offsetLabel((model.reviewSteadyDrift ? proposal.segment.alignedOffset.approximateDouble : proposal.offsetOnlySeconds) * 1_000)); \(AlignmentPresentation.rateLabel(model.reviewSteadyDrift ? proposal.ppm : 0)).")
                            .accessibilityIdentifier("alignment.auto.timing")
                        if analysis.isQuickMatch {
                            Text("One early shared passage matched. Later timing was not verified.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                        Text("Measured source interval \(AlignmentPresentation.formatTime(proposal.segment.groupClockStart.approximateDouble))–\(AlignmentPresentation.formatTime(proposal.segment.groupClockEnd.approximateDouble)); \(analysis.coverage.eligibleCount)/\(analysis.coverage.windowCount) windows, peak \(proposal.provenance.evidenceScore.map { String(format: "%.3f", $0) } ?? "unavailable"), residual p95 \(String(format: "%.3f", proposal.acousticResidualP95Milliseconds)) ms. These are evidence measures, not a probability or clock proof.")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("alignment.auto.evidence")
                        Text(analysis.fingerprintSeconds != nil
                             ? "The full recordings were indexed, but precise timing is verified at selected passages. Short edits between them can still be missed. Review the beginning, middle and end before accepting; this does not approve recorder clock accuracy."
                             : analysis.automaticAttempts != nil
                             ? "The line is supported by sampled regions, not continuous inspection of every frame. Unmeasured intervals can still hide edits or restarts. Review the beginning, middle and end before accepting; this does not approve recorder clock accuracy."
                             : analysis.flags.contains("coverageGap")
                             ? "The silence between the matching regions was verified in both recordings. Accept to retain evidence markers at the first and last reliable windows; this still needs your review."
                             : "Accept to retain evidence markers at the first and last reliable windows. They do not approve recorder clock accuracy.")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("alignment.auto.anchorEvidence")
                        }
                        HStack {
                            Button(model.reviewSteadyDrift ? "Accept measured interval" : "Apply Offset Only") { model.acceptProposal() }
                                .disabled(!model.canAcceptProposal)
                                .accessibilityIdentifier("alignment.auto.accept")
                            if model.reviewSteadyDrift && model.proposalNeedsExtension {
                                Button("Extend to whole recording segment…") { confirmingExtension = true }
                                    .disabled(!model.canAcceptProposal)
                                    .accessibilityIdentifier("alignment.auto.extend")
                            }
                        }
                        Text(!model.reviewSteadyDrift
                             ? "This moves the whole recording segment at original speed. Original recordings are unchanged."
                             : model.proposalNeedsExtension
                             ? "Only measured frames align automatically. The rest stays unplaced unless you explicitly extend this rate and offset beyond the measured audio."
                             : "Accepting maps only the measured recording segment; restarted recording segments and gaps remain separate.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let abstention = analysis.abstention {
                        Label("No reliable match: \(abstention.detail)", systemImage: "exclamationmark.triangle")
                            .accessibilityIdentifier("alignment.auto.abstention")
                        Text(analysis.isQuickMatch
                             ? "Try Deeper Review to look beyond the beginning, or check the assigned speaker channels."
                             : analysis.fingerprintSeconds != nil
                             ? "No automatic timing was applied. Whole-track search does not require an anchor or initial placement. Check the shared speaker channels or try another shared speaker; anchors remain an optional manual fallback."
                             : "No automatic timing was applied. Check the shared speaker channels, try a closer initial placement, or add anchors. Weak or ambiguous matches alone do not establish a recorder restart.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Menu("Deeper Review…") {
                        if analysis.isQuickMatch {
                            Button("Review Offset and Steady Drift") { model.reviewDeeper(adaptive: false) }
                        }
                        Button("Find Offset with Adaptive Analysis") { model.reviewDeeper(adaptive: true, offsetOnly: true) }
                        Button("Review Adaptive Timing for This File") { model.reviewDeeper(adaptive: true) }
                    }
                    .disabled(model.isWorking)
                } else if let state = model.selectedAnalysisState {
                    let copy = AlignmentPresentation.copy(for: state.status)
                    Label("\(copy.heading): \(copy.evidence)",
                          systemImage: copy.isBlocked ? "exclamationmark.triangle" : "info.circle")
                        .accessibilityIdentifier("alignment.auto.refusal")
                } else {
                    Text(model.message)
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = model.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("alignment.auto.error")
                }
                if model.staleAcceptedTiming && model.hasAcceptedRevision {
                    resetAction
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help("Only the chosen speaker channels are compared. Accepting a match moves the target recorder's tracks together; unequal recording lengths need no percentage setting.")
        .accessibilityIdentifier("alignment.auto")
        .confirmationDialog("Apply pitch-preserving timing to this file?", isPresented: $confirmingAdaptiveAcceptance) {
            Button("Accept and retain all audio") {
                model.saveAdaptiveCorrection()
            }
            Button("Keep preview only", role: .cancel) {}
        } message: {
            Text(AlignmentPresentation.adaptiveAcceptanceWarning(includeEstimated: true))
        }
        .confirmationDialog("Restore unmatched audio with estimated timing?", isPresented: $confirmingAdaptiveRestoration) {
            Button("Restore all source audio") {
                if let source = model.selectedWaveformSource {
                    model.saveAdaptiveCorrection(restoringAudio: source)
                }
            }
            Button("Keep current timing", role: .cancel) {}
        } message: {
            Text(AlignmentPresentation.adaptiveAcceptanceWarning(includeEstimated: true))
        }
        .confirmationDialog("Extend the measured timing beyond its evidence?", isPresented: $confirmingExtension) {
            Button("Extend rate and offset to whole recording segment") { model.extendProposalToEpoch() }
            Button("Keep measured interval", role: .cancel) {}
        } message: {
            Text("This extrapolates the proposed time stretch into unmeasured audio. It cannot establish continuity, drift or clock accuracy outside the measured interval. Review playback; the decision is undoable and originals remain unchanged.")
        }
    }

    private var resetAction: some View {
        Button("Reset Alignment…") { model.requestResetAlignment() }
            .disabled(!model.canResetAlignment)
            .accessibilityIdentifier("alignment.auto.startFresh")
    }

    private func dragGroup(
        _ track: AlignmentWaveformTrack, strokes: [AlignmentWaveformStroke],
        drag: DragGesture.Value, geometry: GeometryProxy
    ) {
        if model.listening.effectiveTool == .select {
            waveformFocused = true
            cleanup?.selectedFillerID = nil
            cleanup?.selectedManualCutID = nil
            cleanup?.selectedSpeakerMuteID = nil
            model.selectWaveform(track)
            let origin = geometry.frame(in: .global).minX
            let width = max(1, geometry.size.width)
            model.listening.select(
                from: model.waveformStartSeconds + (drag.startLocation.x - origin) / width * model.waveformDurationSeconds,
                to: model.waveformStartSeconds + (drag.location.x - origin) / width * model.waveformDurationSeconds,
                within: model.waveformViewingBounds)
            return
        }
        guard model.listening.effectiveTool == .move else { return }
        if dragSession == nil {
            let width = geometry.size.width
            guard width > 0, model.trackProcessingOperation == nil,
                  model.waveformMap?.reference.group != track.group else { return }
            let displayTime = model.waveformStartSeconds
                + Double((drag.startLocation.x - geometry.frame(in: .global).minX) / width) * model.waveformDurationSeconds
            guard let originalTime = model.dialogueTime(atDisplayTime: displayTime),
                pick(track, strokes: strokes, time: displayTime, seek: false),
                model.canMoveGroup, model.selectedRow?.groupID == track.group
            else { return }
            model.stopAudition()
            dragSession = AlignmentWaveformDrag(
                startX: drag.startLocation.x, width: width,
                durationSeconds: model.waveformDurationSeconds,
                initialMilliseconds: model.groupDraftMilliseconds,
                group: track.group, snapshot: model.waveformSnapshotID,
                originalTime: originalTime, displayTime: displayTime
            )
            refreshHandCursor()
        }
        guard let session = dragSession else { return }
        guard session.group == track.group, session.snapshot == model.waveformSnapshotID,
              model.canMoveGroup, model.selectedRow?.groupID == session.group,
              let preview = session.previewMilliseconds(at: drag.location.x, projection: model.presentationTimeline)
        else {
            cancelGroupDrag()
            return
        }
        model.groupDraftMilliseconds = preview
    }

    private func finishGroupDrag(_ drag: DragGesture.Value) {
        guard let session = dragSession else { return }
        guard session.snapshot == model.waveformSnapshotID, model.canMoveGroup,
              model.selectedRow?.groupID == session.group,
              let preview = session.previewMilliseconds(at: drag.location.x, projection: model.presentationTimeline)
        else {
            cancelGroupDrag()
            return
        }
        model.groupDraftMilliseconds = preview
        dragSession = nil
        refreshHandCursor()
        model.commitGroupMove()
        updateHandHover(false)
    }

    private func cancelGroupDrag() {
        if let session = dragSession {
            model.groupDraftMilliseconds = session.snapshot == model.waveformSnapshotID
                && model.selectedRow?.groupID == session.group ? session.initialMilliseconds : 0
        }
        dragSession = nil
        refreshHandCursor()
    }

    private func canGrab(_ track: AlignmentWaveformTrack, at x: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, model.listening.effectiveTool == .move else { return false }
        let time = model.waveformStartSeconds + Double(x / width) * model.waveformDurationSeconds
        guard let stroke = AlignmentWaveformProjection.selectedStroke(
            at: time, strokes: model.waveformInteractionStrokes(for: track.id),
            draftEpoch: model.waveformTimingIsDraft ? model.selection : nil,
            ratePPM: model.waveformRatePPM, offsetMilliseconds: model.waveformOffsetMilliseconds
        ) else { return false }
        return model.canMoveWaveform(source: track.id, group: track.group, epoch: stroke.epoch)
    }

    private func updateHandHover(_ hovering: Bool) {
        hoveringMovableWaveform = hovering
        refreshHandCursor()
    }

    private func refreshHandCursor() {
        let cursor: NSCursor? = dragSession != nil ? .closedHand : hoveringMovableWaveform ? .openHand : nil
        if let cursor {
            if handCursorPushed {
                cursor.set()
            } else {
                cursor.push()
                handCursorPushed = true
            }
        } else if handCursorPushed {
            NSCursor.pop()
            handCursorPushed = false
        }
    }

    private func clearHandCursor() {
        hoveringMovableWaveform = false
        if handCursorPushed {
            NSCursor.pop()
            handCursorPushed = false
        }
    }

    @ViewBuilder
    private var dragPreview: some View {
        if dragSession != nil {
            Text("Move \(model.groupDraftMilliseconds / 1_000, specifier: "%+.3f") s · release to save")
                .font(.caption.monospacedDigit())
                .padding(5)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                .padding(5)
                .allowsHitTesting(false)
                .accessibilityIdentifier("alignment.waveforms.dragPreview")
        }
    }

    @ViewBuilder
    private func retainedWaveformDrawing(track: AlignmentWaveformTrack, size: CGSize) -> some View {
        let index = model.retainedWaveformIndex(for: track.id)
        if model.waveformDurationSeconds <= 30, !index.isEmpty {
            let activeGroup = model.selectedRow?.groupID == track.group
            let shift = ((activeGroup ? model.groupDraftMilliseconds : 0)
                + (model.pendingWaveformMove?.displayShift(for: track.group) ?? 0)) / 1_000
            WaveformTrackDrawing(
                snapshot: model.waveformTilesVersion, index: index, size: size,
                start: model.waveformStartSeconds - shift, duration: model.waveformDurationSeconds,
                color: model.trackIdentity(track.id).color, lineWidth: 1.5,
                gain: normalizeView ? model.waveformDisplayGains[track.id] ?? 1 : model.waveformInputGain(for: track),
                draftEpoch: !activeGroup && model.waveformTimingIsDraft ? model.selection : nil,
                draftRatePPM: model.waveformRatePPM,
                draftOffsetMilliseconds: model.waveformOffsetMilliseconds, displayScale: displayScale
            )
            .equatable()
        }
    }

    @ViewBuilder
    private func proposedWaveformDrawing(track: AlignmentWaveformTrack, size: CGSize) -> some View {
        if showProposedAlignment, model.hasWaveformProposal, model.groupDraftMilliseconds == 0,
           !model.waveformTimingIsDraft, let input = model.waveformProposalInput(for: track) {
            AudioTimelineWaveformProposalDrawing(input: input, size: size,
                start: model.waveformStartSeconds, duration: model.waveformDurationSeconds,
                normalized: normalizeView, inputGain: model.waveformInputGain(for: track), displayScale: displayScale)
        }
    }

    @ViewBuilder
    private func cachedOverviewDrawing(track: AlignmentWaveformTrack, size: CGSize, overlay: Bool) -> some View {
        if let index = model.waveformOverviewIndices[track.id], !index.isEmpty {
            let activeGroup = model.selectedRow?.groupID == track.group
            let shift = ((activeGroup ? model.groupDraftMilliseconds : 0)
                + (model.pendingWaveformMove?.displayShift(for: track.group) ?? 0))
                / 1_000
            WaveformTrackDrawing(
                snapshot: model.waveformOverviewSnapshotID, index: index,
                size: size, start: model.waveformStartSeconds - shift, duration: model.waveformDurationSeconds,
                color: model.trackIdentity(track.id).color.opacity(overlay ? 0.8 : 1),
                lineWidth: overlay ? (model.selectedWaveformSource == track.id ? 2 : 1.3) : 1.5,
                gain: normalizeView ? model.waveformOverviewDisplayGains[track.id] ?? 1 : model.waveformInputGain(for: track),
                draftEpoch: !activeGroup && model.waveformTimingIsDraft ? model.selection : nil,
                draftRatePPM: model.waveformRatePPM,
                draftOffsetMilliseconds: model.waveformOffsetMilliseconds,
                displayScale: displayScale
            )
            .equatable()
        }
    }

    @ViewBuilder
    private func waveformDrawing(
        track: AlignmentWaveformTrack,
        slice: EpisodeAlignmentModel.WaveformTileSlice, size: CGSize, overlay: Bool
    ) -> some View {
        let activeGroup = model.selectedRow?.groupID == track.group
        let previewShift = model.pendingWaveformMove?.displayShift(for: track.group) ?? 0
        let groupShift = ((activeGroup ? model.groupDraftMilliseconds : 0) + previewShift)
            / 1_000
        if let index = slice.indices[track.id],
           let clip = AlignmentWaveformProjection.viewportClip(range: slice.range,
            start: model.waveformStartSeconds, duration: model.waveformDurationSeconds,
            width: size.width, shift: groupShift) {
            WaveformTrackDrawing(
                snapshot: slice.snapshot, index: index, size: size,
                start: clip.drawingStart, duration: model.waveformDurationSeconds,
                color: model.trackIdentity(track.id).color.opacity(overlay ? 0.8 : 1),
                lineWidth: overlay ? (model.selectedWaveformSource == track.id ? 2 : 1.3) : 1.5,
                gain: normalizeView ? slice.gains[track.id] ?? 1 : model.waveformInputGain(for: track),
                draftEpoch: !activeGroup && model.waveformTimingIsDraft ? model.selection : nil,
                draftRatePPM: model.waveformRatePPM, draftOffsetMilliseconds: model.waveformOffsetMilliseconds,
                displayScale: displayScale
            )
            .equatable()
            .mask(alignment: .leading) {
                Rectangle()
                    .frame(width: clip.width)
                    .offset(x: clip.origin)
            }
        }
    }

    private func x(_ time: Double, width: Double) -> Double {
        guard time.isFinite, model.waveformStartSeconds.isFinite,
              model.waveformDurationSeconds > 0 else { return -1 }
        return (time - model.waveformStartSeconds) / model.waveformDurationSeconds * width
    }

    @discardableResult
    private func pick(
        _ track: AlignmentWaveformTrack, strokes: [AlignmentWaveformStroke],
        time: Double, seek: Bool = true
    ) -> Bool {
        guard let selected = AlignmentWaveformProjection.selectedStroke(
            at: time, strokes: strokes,
            draftEpoch: model.waveformTimingIsDraft ? model.selection : nil,
            ratePPM: model.waveformRatePPM, offsetMilliseconds: model.waveformOffsetMilliseconds
        ) else { return false }
        if let sourceSeconds = AlignmentWaveformProjection.anchorSourceSeconds(at: time, stroke: selected) {
            model.selectWaveformAnchorPoint(track, position: selected, sourceSeconds: sourceSeconds)
        }
        if model.waveformMap?.reference.group == track.group {
            guard let aligned = model.dialogueTime(atDisplayTime: time) else { return false }
            model.waveformReferencePoint = aligned
        } else {
            model.selectWaveform(track, epoch: selected.epoch)
            if let point = model.waveformPickedPoint, point.source == track.id {
                model.waveformTargetPoint = point.sourceSeconds
            } else {
                model.waveformTargetPoint = selected.sourceSeconds
            }
        }
        if seek { model.seekEnabledTracks(to: time) }
        return true
    }

}
