import AppKit
import Foundation
import SwiftUI
import WWAlignPipeline
import WWCore
import WWPersistence

struct EpisodeAlignmentContent: View {
    @Bindable var state: ShowWindowState
    let episodeID: EpisodeID
    @State private var model: EpisodeAlignmentModel?
    @State private var startupError: String?

    var body: some View {
        Group {
            if let model {
                AlignmentContentHost(state: state, model: model, showInspector: {
                    state.workspaceInspector = .recording
                    state.inspectorPresented = true
                })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let startupError {
                ContentUnavailableView(
                    "Alignment unavailable",
                    systemImage: "waveform.badge.exclamationmark",
                    description: Text(startupError)
                )
                .accessibilityIdentifier("alignment.startupError")
            } else {
                ProgressView("Preparing Alignment")
                    .accessibilityIdentifier("alignment.preparing")
            }
        }
        .task(id: episodeID) {
            if let existing = state.alignmentModel, existing.episodeID == episodeID {
                model = existing
                existing.load()
                existing.synchronizeWaveforms()
                await state.cleanupModel?.refresh()
                return
            }
            startupError = nil
            do {
                guard let document = state.store.document else { return }
                let runtime = try await AlignmentRuntimeProvider.runtime(
                    for: document,
                    episode: episodeID
                )
                try Task.checkCancellation()
                guard state.selectedEpisodeID == episodeID, state.destination == .alignment else { return }
                if let existing = state.alignmentModel, existing.episodeID == episodeID {
                    model = existing
                    return
                }
                let value = EpisodeAlignmentModel(document: document, episodeID: episodeID, runtime: runtime,
                                                  listening: state.listeningState(for: episodeID))
                model = value
                state.alignmentModel = value
                let cleanup = EpisodeCleanupModel(state: state, episodeID: episodeID, runtime: runtime)
                cleanup.connectWorkspace(to: value)
                state.cleanupModel = cleanup
                value.load()
                value.loadWaveforms()
                value.ensureWaveformOverview()
                await cleanup.refresh()
            } catch is CancellationError {
                return
            } catch {
                startupError = String(describing: error)
            }
        }
        .onChange(of: state.store.residentModel) { prior, current in
            guard let model else { return }
            if !current.hasSameMediaInputs(as: prior, in: episodeID) { model.stopAudition() }
            model.load()
            model.synchronizeWaveforms()
            state.cleanupModel?.modelDidChange()
        }
        .task(id: state.selectedEpisode.map { EpisodeMediaInputs($0, includingWorkingRange: true) }) {
            await state.cleanupModel?.refresh()
        }
        .onChange(of: model?.listening.playback) { _, _ in model?.refreshListeningGains() }
        .onChange(of: model?.waveformStartSeconds, initial: true) { _, value in
            if let value { state.cleanupModel?.windowStart = value }
        }
        .onChange(of: model?.waveformDurationSeconds, initial: true) { _, value in
            if let value { state.cleanupModel?.windowDuration = value }
        }
        .onChange(of: model?.waveformPlayheadSeconds, initial: true) { _, value in
            if let value { state.cleanupModel?.playhead = value }
        }
        .onChange(of: state.cleanupModel?.selectedFillerID) { _, _ in
            guard let review = state.cleanupModel?.selectedFiller else { return }
            model?.listening.selection = state.cleanupModel?.displayRange(
                start: review.bounds.alignedStart, end: review.bounds.alignedEnd)
        }
        .onChange(of: state.saveStatus.state, initial: false) { _, _ in
            model?.clearAlignmentSaveWarningIfVerified()
            guard let document = state.store.document,
                  document.status.saveStatus.state.isVerifiedOnDisk,
                  document.verifiedModel == state.store.residentModel,
                  let model else { return }
            if model.waveformNeedsRefreshAfterSave {
                model.synchronizeWaveforms()
            }
            model.ensureWaveformOverview()
        }
        .onDisappear {
            state.alignmentWorkspaceDidDisappear()
        }
    }
}

private struct AlignmentContentHost: NSViewRepresentable {
    let state: ShowWindowState
    let model: EpisodeAlignmentModel
    let showInspector: () -> Void

    func makeNSView(context: Context) -> HostedView {
        HostedView(state: state, model: model, showInspector: showInspector)
    }

    func updateNSView(_ nsView: HostedView, context: Context) {
        nsView.hostingView.rootView = AlignmentWorkspace(state: state, model: model, showInspector: showInspector)
    }

    final class HostedView: NSView {
        let hostingView: NSHostingView<AlignmentWorkspace>

        init(state: ShowWindowState, model: EpisodeAlignmentModel, showInspector: @escaping () -> Void) {
            hostingView = NSHostingView(rootView: AlignmentWorkspace(state: state, model: model, showInspector: showInspector))
            hostingView.sizingOptions = []
            // The hosting view is the single labeled container for the workspace. Labeling it on the
            // AppKit side keeps the SwiftUI tree untouched: `accessibilityElement(children: .contain)`
            // on the SwiftUI root absorbed the scroll area's identifier and hid it from assistive
            // clients entirely (#219). `HostedView` itself stays a pass-through so only one group exists.
            hostingView.setAccessibilityElement(true)
            hostingView.setAccessibilityRole(.group)
            hostingView.setAccessibilityLabel("Alignment workspace")
            hostingView.setAccessibilityIdentifier("ww.alignment.workspaceRoot")
            super.init(frame: .zero)
            setAccessibilityElement(false)
            hostingView.frame = bounds
            hostingView.autoresizingMask = [.width, .height]
            addSubview(hostingView)
        }

        required init?(coder: NSCoder) { nil }

        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
    }
}

struct AlignmentWorkspace: View {
    @Bindable var state: ShowWindowState
    @Bindable var model: EpisodeAlignmentModel
    let showInspector: () -> Void

    var body: some View {
        waveforms
        .safeAreaInset(edge: .top, spacing: 0) {
            AudioWorkspaceActions(state: state, alignment: model)
                .background(.bar)
                .overlay(alignment: .bottom) { Divider() }
        }
        .onAppear { AlignmentKeyHandler.install() }
        .onChange(of: model.requestedAnchorFocus) { _, anchor in
            if anchor != nil { revealAlignmentInspector() }
        }
        .onChange(of: model.requestedEpochFocus) { _, epoch in
            if epoch != nil { revealAlignmentInspector() }
        }
        .onChange(of: model.editorRequest) { _, request in
            if request != nil { revealAlignmentInspector() }
        }
        .sheet(item: Binding(get: { model.audioEditor.importer.review }, set: {
            model.audioEditor.importer.review = $0
        }), onDismiss: { model.audioEditor.importer.reviewDidDismiss() }) { review in
            AudioImportReviewSheet(review: review, cancel: { model.audioEditor.importer.cancel() },
                apply: { model.audioEditor.importer.commit($0) })
        }
        .onChange(of: model.audioEditor.importer.completedClips) { _, clips in
            model.audioEditor.refresh()
            if let clip = clips.first { model.audioEditor.select(clip) }
        }
        .onChange(of: model.audioEditor.geometryVersion) { _, _ in model.synchronizeCuts() }
        .onChange(of: model.audioEditor.importer.processing) { _, current in
            if current == nil { model.audioEditor.refresh() }
        }
    }

    struct AlignmentBottomPane: View {
        @Bindable var state: ShowWindowState
        @Bindable var model: EpisodeAlignmentModel

        var body: some View {
            GeometryReader { geometry in
            VStack(spacing: 0) {
                HStack {
                    Picker("Bottom pane", selection: $state.bottomPaneContent) {
                        ForEach(EpisodeBottomPaneContent.allCases, id: \.self) {
                            Text($0 == .recordings ? "Recordings" : $0.rawValue).tag($0)
                        }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 380)
                    .accessibilityIdentifier("ww.bottomPane.content")
                    Spacer()
                    if !state.workspaceIsDetached(state.bottomPaneContent) {
                        Button("Detach \(state.bottomPaneContent.rawValue)", systemImage: "arrow.up.forward.square") {
                            state.detachWorkspace(state.bottomPaneContent)
                        }
                        .labelStyle(.iconOnly)
                        .help("Open this workspace in a separate window for this episode.")
                        .accessibilityIdentifier(state.bottomPaneContent == .review ? "ww.review.detach"
                            : state.bottomPaneContent == .mixer ? "ww.bottomPane.detachMixer" : "ww.bottomPane.detach")
                    }
                    Button("Hide bottom pane", systemImage: "xmark") { state.bottomPanePresented = false }
                        .labelStyle(.iconOnly).accessibilityIdentifier("ww.bottomPane.hide")
                }.padding(6)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Divider()
                Group {
                if state.bottomPaneContent == .recordings || state.bottomPaneContent == .alignment {
                    if state.workspaceIsDetached(state.bottomPaneContent) {
                        VStack(spacing: 8) {
                            Text("\(state.bottomPaneContent.rawValue) is in a separate window.")
                            HStack {
                                Button("Show Window") { state.detachWorkspace(state.bottomPaneContent) }
                                Button("Reattach") { state.reattachWorkspace(state.bottomPaneContent) }
                            }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        EpisodeWorkbenchContent(state: state, content: state.bottomPaneContent)
                    }
                } else if state.bottomPaneContent == .review, let cleanup = state.cleanupModel {
                    if state.reviewPresentation.isDetached {
                        VStack(spacing: 8) {
                            Text("Transcript & Review is in a separate window.")
                            HStack {
                                Button("Show Review Window") { state.reviewPresentation.detach() }
                                    .accessibilityIdentifier("ww.review.focusDetached")
                                Button("Reattach") { state.reviewPresentation.reattach() }
                                    .accessibilityIdentifier("ww.review.reattach")
                            }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        FillerReviewPanel(model: cleanup)
                    }
                } else if state.bottomPaneContent == .mixer {
                    if state.mixerPresentation.isDetached {
                        VStack(spacing: 8) {
                            Text("Mixer is in a separate window.")
                            HStack {
                                Button("Show Mixer Window") { state.mixerPresentation.detach() }
                                    .accessibilityIdentifier("ww.mixer.focusDetached")
                                Button("Reattach") { state.mixerPresentation.reattach() }
                                    .accessibilityIdentifier("ww.mixer.reattach")
                            }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        MixerView(presentation: state.mixerPresentation)
                    }
                }
                }
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                .contentShape(Rectangle())
                .clipped()
                .allowsHitTesting(geometry.size.height >= 120)
                .accessibilityHidden(geometry.size.height < 120)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
            }
            .frame(minHeight: 0, maxHeight: 1200)
            .clipped()
            .background {
                ReviewPanelSplitState(height: Binding(
                    get: { model.listening.workspace.reviewPanelHeight },
                    set: { model.listening.workspace.reviewPanelHeight = $0 }
                ))
                .id(model.episodeID)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }

    private var waveforms: some View {
        AlignmentWaveformView(model: model, cleanup: state.cleanupModel,
            showTranscript: {
                state.openWorkspace(.review)
            }, showInspector: showInspector, sourceEditingEnabled: state.canEdit, workspaceState: state)
    }

    private func revealAlignmentInspector() {
        state.openWorkspace(.alignment)
    }
}

struct AlignmentDetailInspector: View {
    @Bindable var state: ShowWindowState
    @Bindable var model: EpisodeAlignmentModel

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                Text("Alignment").font(.headline).accessibilityAddTraits(.isHeader)
                Text("Episode-wide recorder groups and recording segments. Select a segment to inspect its anchors and timing.")
                    .font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 12) {
                ScrollView(.horizontal) {
                    AlignmentOutlineTable(model: model)
                        .frame(width: 880, height: 240)
                }
                .id("ww.alignment.groupSection")

                GroupBox("Anchors for \(model.selectedRow?.epochLabel ?? "selected recording segment")") {
                    ScrollView(.horizontal) {
                    Table(model.selectedAnchors, selection: $model.anchorSelection) {
                        TableColumn("Source time") { anchor in
                            Text(AlignmentPresentation.formatTime(anchor.sourceSeconds))
                                .accessibilityLabel("Source time")
                                .accessibilityValue(AlignmentPresentation.formatTime(anchor.sourceSeconds))
                                .accessibilityIdentifier("ww.alignment.anchor.\(anchor.id).sourceTime")
                        }
                        .width(ideal: 130)
                        TableColumn("Group time") { anchor in
                            Text(AlignmentPresentation.formatTime(anchor.groupSeconds))
                                .accessibilityLabel("Group time")
                                .accessibilityValue(AlignmentPresentation.formatTime(anchor.groupSeconds))
                                .accessibilityIdentifier("ww.alignment.anchor.\(anchor.id).groupTime")
                        }
                        .width(ideal: 130)
                        TableColumn("Aligned time") { anchor in
                            Text(AlignmentPresentation.formatTime(anchor.alignedSeconds))
                                .accessibilityLabel("Aligned time")
                                .accessibilityValue(AlignmentPresentation.formatTime(anchor.alignedSeconds))
                                .accessibilityIdentifier("ww.alignment.anchor.\(anchor.id).alignedTime")
                        }
                        .width(ideal: 130)
                    }
                    .frame(width: 440, height: 120)
                    .accessibilityLabel("Alignment anchors")
                    .accessibilityIdentifier("ww.alignment.anchors")
                    }
                }
                .id("ww.alignment.anchorSection")

                VStack(alignment: .leading, spacing: 8) {
                    if model.canAcceptProposal {
                    Button(model.selectedAnalysis != nil && !model.reviewSteadyDrift
                           ? "Apply Offset Only" : "Accept measured interval") { model.acceptProposal() }
                        .disabled(!model.canAcceptProposal)
                        .help("Accept only the measured audio interval; unmeasured frames stay unplaced.")
                        .accessibilityIdentifier("alignment.acceptProposal")
                    Button("Reject") { model.rejectProposal() }
                        .disabled(!model.canAcceptProposal)
                        .help("Reject this proposal and leave the recording segment unsupported.")
                        .accessibilityIdentifier("alignment.rejectProposal")
                    }
                    Button("Edit Numerically…") { model.requestNumericEditor() }
                        .disabled(!model.canCorrect)
                        .help(model.canCorrect ? "Type a signed rate and offset correction." : "Select a recording segment that can be timed manually.")
                        .accessibilityIdentifier("alignment.editNumeric")
                    Button("Place Anchors…") { model.requestAnchorEditor() }
                        .disabled(!model.canCorrect)
                        .help(model.canCorrect ? "Type source and aligned time anchors." : "Select a recording segment that can be timed manually.")
                        .accessibilityIdentifier("alignment.placeAnchors")
                    if !model.canCorrect && !model.canAcceptProposal {
                        Text("Select a recording segment to edit its timing. The reference remains fixed.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Menu("Anchor actions", systemImage: "pin") {
                    Button("Place Anchor at Playhead") { model.placeAnchorAtPlayhead() }
                        .disabled(!model.canPlaceAnchorAtPlayhead)
                        .help(
                            model.canPlaceAnchorAtPlayhead
                                ? "Append an anchor at the stopped audition position."
                                : "Stop audition on a recording segment that already has a persisted anchor map."
                        )
                        .accessibilityIdentifier("alignment.placeAnchorAtPlayhead")
                    Button("Delete Anchor") { model.requestDeleteSelectedAnchor() }
                        .disabled(model.anchorSelection == nil)
                        .help(model.anchorSelection == nil ? "Select an anchor first." : "Delete the selected anchor.")
                        .accessibilityIdentifier("alignment.deleteAnchor")
                    Button("Edit Anchor…") { model.requestSelectedAnchorEditor() }
                        .disabled(model.anchorSelection == nil)
                        .help(model.anchorSelection == nil
                              ? "Select an anchor first."
                              : "Type the selected anchor's aligned time.")
                        .accessibilityIdentifier("alignment.editAnchor")
                    Button("Start New Recording Segment at Anchor") { model.startNewEpochAtSelectedAnchor() }
                        .disabled(!model.canStartNewEpoch)
                        .help(model.canStartNewEpoch
                              ? "Split this occurrence at the selected anchor."
                              : "Select an anchor inside an accepted map's recorded span, not at either end.")
                        .accessibilityIdentifier("alignment.startNewEpoch")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Alignment timing actions")
                .accessibilityIdentifier("ww.alignment.actions")

                GroupBox("Audition") {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Start") {
                            TextField("Start", value: $model.auditionStartSeconds, format: .number.precision(.fractionLength(3)))
                                .frame(width: 100)
                                .accessibilityValue("\(AlignmentPresentation.formatTime(model.auditionStartSeconds))")
                                .accessibilityIdentifier("ww.alignment.audition.range.start")
                        }
                        LabeledContent("Duration") {
                            TextField("Duration", value: $model.auditionDurationSeconds, format: .number.precision(.fractionLength(3)))
                                .frame(width: 100)
                                .accessibilityValue("\(AlignmentPresentation.formatTime(model.auditionDurationSeconds))")
                                .accessibilityIdentifier("ww.alignment.audition.range.duration")
                        }
                        Button(model.canStopAudition ? "Stop" : "Play") {
                            model.canStopAudition ? model.stopAudition() : model.auditionSelection()
                        }
                        .disabled(!model.canAudition && !model.canStopAudition)
                        .help(model.canAudition ? "Play the selected source range. Nothing is exported." : "Select a mapped recording segment with an available source.")
                        .accessibilityIdentifier("ww.alignment.audition.play")
                    }
                    .frame(maxWidth: 240, alignment: .leading)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Audition settings")
                }
                .accessibilityIdentifier("ww.alignment.audition")

                if let region = model.selectedRegion {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(region.copy.heading, systemImage: region.copy.symbol)
                            .font(.callout.weight(.semibold))
                            .accessibilityLabel("Audition position state")
                            .accessibilityValue(region.copy.heading)
                            .accessibilityIdentifier("ww.alignment.region.heading")
                        Text(region.copy.evidence)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("ww.alignment.region.evidence")
                        HStack {
                            ForEach(region.copy.remedies, id: \.self) { remedy in
                                Button(remedy) { model.goToRegionRemedy(remedy) }
                                    .accessibilityIdentifier(
                                        "ww.alignment.region.remedy.\(remedy.replacingOccurrences(of: " ", with: "-"))"
                                    )
                            }
                        }
                    }
                    .padding(8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("ww.alignment.region")
                }
                }

                Text(model.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("alignment.status")
                Text(model.dependents)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("ww.alignment.dependents")
                Text(model.auditionLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("alignment.auditionStatus")
                if let error = model.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                        .padding(8)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityIdentifier("alignment.error")
                }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .accessibilityLabel("Alignment workspace")
            .accessibilityIdentifier("ww.inspector.alignment.details")
            .safeAreaInset(edge: .top, spacing: 0) {
                if model.needsAlignmentSave {
                    VStack(alignment: .leading, spacing: 6) {
                        if case .saving = state.saveStatus.state {
                            ProgressView("Saving and verifying the show…")
                                .controlSize(.small)
                        } else {
                            Label("Save the show to verify the current alignment before analyzing again.",
                                  systemImage: "exclamationmark.triangle")
                            Button("Save and Verify") { state.saveShow(nil) }
                                .disabled(!state.canEdit)
                                .accessibilityIdentifier("ww.alignment.saveAndVerify")
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
                    .overlay(alignment: .bottom) { Divider() }
                }
            }
            .onChange(of: model.requestedAnchorFocus, initial: true) { _, anchor in
                guard let anchor else { return }
                scrollProxy.scrollTo("ww.alignment.anchorSection", anchor: .center)
                AlignmentAnchorFocus.focus(anchor: anchor, model: model, in: NSApp.keyWindow)
            }
            .onChange(of: model.requestedEpochFocus, initial: true) { _, epoch in
                guard let epoch else { return }
                scrollProxy.scrollTo("ww.alignment.groupSection", anchor: .top)
                AlignmentEpochFocus.focus(epoch: epoch, model: model, in: NSApp.keyWindow)
            }
            .sheet(item: $model.editorRequest) { request in
                switch request {
                case .numeric: NumericTimingSheet(model: model)
                case .anchors: AnchorTimingSheet(model: model)
                case let .anchor(anchorID): EditAnchorSheet(model: model, anchorID: anchorID)
                }
            }
        }
    }

}

private struct AlignmentOutlineTable: View {
    @Bindable var model: EpisodeAlignmentModel
    @State private var selection: AlignmentOutlineRow.ID?

    var body: some View {
        Table(of: AlignmentOutlineRow.self, selection: $selection) {
            // An epoch row leaves this column blank because its group is named on the row above, so the
            // cell is described explicitly rather than left silent (#219 audit).
            TableColumn("Recorder Group") { row in
                Text(row.groupName.isEmpty ? " " : row.groupName)
                    .accessibilityLabel(
                        row.groupName.isEmpty ? "\(row.epochLabel), in the group above" : row.groupName
                    )
            }
            .width(ideal: 170)
            TableColumn("Recording Segment") { row in
                Text(row.epochLabel)
            }
            .width(ideal: 140)
            TableColumn("Sources") { row in
                Text(row.sourceNames)
            }
            .width(ideal: 210)
            TableColumn("State") { row in
                AlignmentStateCell(row: row)
            }
            .width(ideal: 150)
            TableColumn("Rate") { row in
                Text(row.rateText)
                    .accessibilityLabel("Rate correction")
                    .accessibilityIdentifier(row.rateIdentifier)
            }
            .width(ideal: 100)
            TableColumn("Offset") { row in
                Text(row.offsetText)
                    .accessibilityLabel("Offset")
                    .accessibilityIdentifier(row.offsetIdentifier)
            }
            .width(ideal: 100)
        } rows: {
            ForEach(outlineRows) { group in
                DisclosureTableRow(group, isExpanded: expansionBinding(for: group.id)) {
                    ForEach(group.children ?? []) { epoch in
                        TableRow(epoch)
                    }
                }
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .accessibilityLabel("Recorder groups and recording segments")
        .accessibilityIdentifier("ww.alignment.groups")
        .onAppear {
            selection = model.selection.map(AlignmentOutlineRow.ID.epoch)
        }
        .onChange(of: selection) { _, value in
            model.selection = value?.epochID
        }
        .onChange(of: model.selection) { _, value in
            selection = value.map(AlignmentOutlineRow.ID.epoch)
        }
    }

    private var outlineRows: [AlignmentOutlineRow] {
        var order: [RecorderGroupID] = []
        var grouped: [RecorderGroupID: [AlignmentRow]] = [:]
        for row in model.rows {
            if grouped[row.groupID] == nil { order.append(row.groupID) }
            grouped[row.groupID, default: []].append(row)
        }
        return order.compactMap { groupID in
            guard let epochs = grouped[groupID], let first = epochs.first else { return nil }
            return AlignmentOutlineRow(
                id: .group(groupID),
                groupName: first.groupName,
                epochLabel: "\(epochs.count) recording segment\(epochs.count == 1 ? "" : "s")",
                sourceNames: "\(Set(epochs.flatMap { $0.sourceNames.split(separator: ",").map(String.init) }).count) sources",
                state: nil,
                ratePPM: nil,
                offsetMilliseconds: nil,
                children: epochs.map(AlignmentOutlineRow.init)
            )
        }
    }

    private func expansionBinding(for id: AlignmentOutlineRow.ID) -> Binding<Bool> {
        Binding(
            get: { id.groupID.map { !model.collapsedAlignmentGroups.contains($0) } ?? true },
            set: { expanded in
                guard let group = id.groupID else { return }
                if expanded { model.collapsedAlignmentGroups.remove(group) }
                else { model.collapsedAlignmentGroups.insert(group) }
            }
        )
    }
}

@MainActor
private enum AlignmentEpochFocus {
    static func focus(epoch: RecordingEpochID, model: EpisodeAlignmentModel, in window: NSWindow?) {
        DispatchQueue.main.async {
            attempt(epoch: epoch, model: model, in: window, remaining: 30)
        }
    }

    private static func attempt(
        epoch: RecordingEpochID,
        model: EpisodeAlignmentModel,
        in window: NSWindow?,
        remaining: Int
    ) {
        guard model.requestedEpochFocus == epoch else { return }
        guard let window, window.attachedSheet == nil,
              let table = AlignmentTableLookup.table(identifier: "ww.alignment.groups", in: window.contentView),
              table.selectedRow >= 0
        else {
            guard remaining > 1 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                attempt(epoch: epoch, model: model, in: window, remaining: remaining - 1)
            }
            return
        }
        table.scrollRowToVisible(table.selectedRow)
        _ = window.makeFirstResponder(table)
        if window.firstResponder === table {
            model.requestedEpochFocus = nil
            return
        }
        guard remaining > 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            attempt(epoch: epoch, model: model, in: window, remaining: remaining - 1)
        }
    }
}

@MainActor
private enum AlignmentTableLookup {
    static func table(identifier: String, in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        if view.accessibilityIdentifier() == identifier {
            if let table = view as? NSTableView { return table }
            if let table = firstTable(in: view) { return table }
        }
        for child in view.subviews {
            if let table = table(identifier: identifier, in: child) { return table }
        }
        return nil
    }

    private static func firstTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = firstTable(in: child) { return table }
        }
        return nil
    }
}

private struct AlignmentStateCell: View {
    let row: AlignmentOutlineRow

    var body: some View {
        if let state = row.state, let epochID = row.epochID {
            Label(state.heading, systemImage: state.symbol)
                .accessibilityLabel("\(state.heading). \(state.evidence)")
                .accessibilityIdentifier("ww.alignment.epoch.\(epochID).state")
        } else {
            Text("—").accessibilityLabel("Group summary")
        }
    }
}

private struct AlignmentOutlineRow: Identifiable {
        enum ID: Hashable {
            case group(RecorderGroupID)
            case epoch(RecordingEpochID)

            var epochID: RecordingEpochID? {
                guard case let .epoch(id) = self else { return nil }
                return id
            }

            var groupID: RecorderGroupID? {
                guard case let .group(id) = self else { return nil }
                return id
            }
        }

        var id: ID
        var groupName: String
        var epochLabel: String
        var sourceNames: String
        var state: AlignmentStateCopy?
        var ratePPM: Double?
        var offsetMilliseconds: Double?
        var children: [AlignmentOutlineRow]?

        var epochID: RecordingEpochID? { id.epochID }
        var rateIdentifier: String {
            epochID.map { "ww.alignment.epoch.\($0).rate" } ?? "ww.alignment.group.rate"
        }
        var offsetIdentifier: String {
            epochID.map { "ww.alignment.epoch.\($0).offset" } ?? "ww.alignment.group.offset"
        }
        var rateText: String {
            guard let ratePPM else { return "—" }
            return String(format: "%+.3f ppm", ratePPM)
        }
        var offsetText: String {
            guard let offsetMilliseconds else { return "—" }
            return String(format: "%+.3f ms", offsetMilliseconds)
        }

        init(
            id: ID,
            groupName: String,
            epochLabel: String,
            sourceNames: String,
            state: AlignmentStateCopy?,
            ratePPM: Double?,
            offsetMilliseconds: Double?,
            children: [AlignmentOutlineRow]?
        ) {
            self.id = id
            self.groupName = groupName
            self.epochLabel = epochLabel
            self.sourceNames = sourceNames
            self.state = state
            self.ratePPM = ratePPM
            self.offsetMilliseconds = offsetMilliseconds
            self.children = children
        }

        init(_ row: AlignmentRow) {
            id = .epoch(row.epochID)
            groupName = ""
            epochLabel = row.epochLabel
            sourceNames = row.sourceNames
            state = row.state
            ratePPM = row.ratePPM
            offsetMilliseconds = row.offsetMilliseconds
            children = nil
    }
}

@MainActor
private enum AlignmentAnchorFocus {
    static func focus(anchor: Int, model: EpisodeAlignmentModel, in window: NSWindow?) {
        DispatchQueue.main.async {
            attempt(anchor: anchor, model: model, in: window, remaining: 30)
        }
    }

    private static func attempt(
        anchor: Int,
        model: EpisodeAlignmentModel,
        in window: NSWindow?,
        remaining: Int
    ) {
        guard model.requestedAnchorFocus == anchor else { return }
        if let window, window.attachedSheet == nil,
           let table = AlignmentTableLookup.table(identifier: "ww.alignment.anchors", in: window.contentView),
           let row = model.selectedAnchors.firstIndex(where: { $0.id == anchor }),
           row < table.numberOfRows {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
            _ = window.makeFirstResponder(table)
            if window.firstResponder === table {
                model.requestedAnchorFocus = nil
                return
            }
        }
        guard remaining > 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            attempt(anchor: anchor, model: model, in: window, remaining: remaining - 1)
        }
    }
}

@MainActor
enum AlignmentKeyHandler {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event) ? nil : event
        }
    }

    static func handle(_ event: NSEvent) -> Bool {
        guard let window = event.window ?? NSApp.keyWindow,
              window.attachedSheet == nil,
              let state = ShowWindowRegistry.state(for: window)
        else { return false }

        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let space = event.keyCode == 49 || event.charactersIgnoringModifiers == " "
        if state.destination == .review, space, modifiers.isEmpty || modifiers == .shift,
           let cleanup = state.cleanupModel, cleanup.hasActiveSelection, !hasInteractiveFocus(in: window),
           cleanup.canNavigate, !cleanup.isBusy, !cleanup.isRefreshing {
            if !event.isARepeat { cleanup.toggleTimelinePlayback(withContext: modifiers == .shift) }
            return true
        }
        guard state.destination == .alignment, let model = state.alignmentModel else { return false }
        if space, modifiers == .shift, model.hasActiveSelection, !hasInteractiveFocus(in: window) {
            if !event.isARepeat, TrackProcessingOperation.current(alignment: model, cleanup: state.cleanupModel) == nil {
                model.toggleTimelinePlayback(cleanup: state.cleanupModel, withContext: true)
            }
            return true
        }
        if event.keyCode == 53, modifiers.isEmpty, model.canStopAudition {
            model.stopAudition()
            return true
        }
        if (event.keyCode == 36 || event.keyCode == 76), modifiers == .command {
            if TrackProcessingOperation.current(alignment: model, cleanup: state.cleanupModel) == nil {
                model.auditionSelection()
            }
            return true
        }
        guard modifiers.isEmpty else { return false }
        if space, handleTimelineKey(.space, repeating: event.isARepeat, in: window) { return true }
        let left = event.keyCode == 123 || event.charactersIgnoringModifiers == "\u{f702}"
        let right = event.keyCode == 124 || event.charactersIgnoringModifiers == "\u{f703}"
        if (left || right),
           handleTimelineKey(left ? .leftArrow : .rightArrow, repeating: event.isARepeat, in: window) { return true }
        guard TrackProcessingOperation.current(alignment: model, cleanup: state.cleanupModel) == nil else { return false }
        guard !(window.firstResponder is NSTextView) else { return false }
        if event.keyCode == 51, isInside("ww.alignment.anchors", responder: window.firstResponder) {
            model.requestDeleteSelectedAnchor()
            return true
        }
        guard event.keyCode == 36 || event.keyCode == 76 else { return false }
        if isInside("ww.alignment.anchors", responder: window.firstResponder) {
            model.requestSelectedAnchorEditor()
            return true
        }
        if isInside("ww.alignment.groups", responder: window.firstResponder) {
            model.requestNumericEditor()
            return true
        }
        if model.anchorSelection != nil {
            model.requestSelectedAnchorEditor()
            return true
        }
        return false
    }

    private static func handleTimelineKey(_ key: KeyEquivalent, repeating: Bool, in window: NSWindow?) -> Bool {
        guard let window, window.attachedSheet == nil,
              let state = ShowWindowRegistry.state(for: window), state.destination == .alignment,
              let model = state.alignmentModel, !hasInteractiveFocus(in: window) else { return false }
        if TrackProcessingOperation.current(alignment: model, cleanup: state.cleanupModel) != nil {
            if key == .space, !repeating, model.canStopAudition { model.pauseEnabledTracks() }
            return key == .space || key == .leftArrow || key == .rightArrow
        }
        if key == .space {
            if !repeating { model.toggleTimelinePlayback(cleanup: state.cleanupModel) }
            return true
        }
        guard key == .leftArrow || key == .rightArrow,
              model.selectedWaveformSource != nil || isInside("ww.alignment.workspaceRoot", responder: window.firstResponder)
                || window.firstResponder === window else { return false }
        let seconds = AppSettings.shared.timelineJumpInterval.seconds
        model.jumpEnabledTracks(by: key == .leftArrow ? -seconds : seconds)
        return true
    }

    static func hasInteractiveFocus(in window: NSWindow) -> Bool {
        if window.firstResponder is NSTextView || window.firstResponder is NSControl { return true }
        if isInside("ww.review.panel", responder: window.firstResponder)
            || isInside("ww.inspector", responder: window.firstResponder) { return true }
        let controls: Set<NSAccessibility.Role> = [
            .button, .checkBox, .radioButton, .popUpButton, .comboBox, .textField, .textArea,
            .slider, .incrementor, .table, .outline, .list, .row, .cell, .tabGroup,
            .menu, .menuItem, .link, .splitter, .scrollBar, .disclosureTriangle,
        ]
        if let view = window.firstResponder as? NSView, let role = view.accessibilityRole(),
           controls.contains(role) { return true }
        if window.isKeyWindow,
           let role = accessibilityRole(of: NSApp.accessibilityFocusedUIElement), controls.contains(role) { return true }
        return false
    }

    private static func accessibilityRole(of element: Any?) -> NSAccessibility.Role? {
        if let element = element as? any NSAccessibilityProtocol { return element.accessibilityRole() }
        // SwiftUI accessibility nodes implement the public selector without adopting the formal protocol.
        let selector = #selector(NSAccessibilityProtocol.accessibilityRole)
        guard let object = element as? NSObject, object.responds(to: selector),
              let value = object.perform(selector)?.takeUnretainedValue() as? String else { return nil }
        return NSAccessibility.Role(rawValue: value)
    }

    private static func isInside(_ identifier: String, responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if current.accessibilityIdentifier() == identifier { return true }
            view = current.superview
        }
        return false
    }
}

struct AlignmentInspectorView: View {
    @Bindable var model: EpisodeAlignmentModel
    let manageRecordings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recording / channel")
                .font(.headline)
            Picker("Recording", selection: Binding(
                get: { model.selectedWaveformSource },
                set: { source in
                    if let track = model.waveformTracks.first(where: { $0.id == source }) {
                        model.selectWaveform(track)
                    }
                }
            )) {
                Text("Select a recording").tag(Optional<SourceID>.none)
                ForEach(model.waveformTracks) { track in
                    Text("\(track.groupName) · \(track.name)").tag(Optional(track.id))
                }
            }
            .labelsHidden()
            .accessibilityIdentifier("ww.inspector.alignment.recording")
            Button("Recordings & Speakers…", action: manageRecordings)
                .help("Add recordings, edit recorder groups, and manage speakers.")
                .accessibilityIdentifier("ww.inspector.alignment.manageRecordings")
            if let track = model.selectedWaveform {
                Divider()
                Text(track.groupName).font(.subheadline.weight(.semibold))
                Text(track.name).font(.caption).foregroundStyle(.secondary)
                AlignmentTrackAssignmentControls(model: model, track: track)
                Text("Recording listening").font(.caption.weight(.semibold))
                AudioTimelineListeningButtons(listening: model.listening, scope: .source(track.id), name: track.name,
                                              changed: { model.refreshListeningGains() })
                Text("Recorder-group listening").font(.caption.weight(.semibold))
                AudioTimelineListeningButtons(listening: model.listening, scope: .recorder(track.group), name: track.groupName,
                                              changed: { model.refreshListeningGains() })
                DisclosureGroup("Alignment and comparison") {
                if track.envelope.channelCount > 1 {
                    Picker("Comparison channel", selection: $model.waveformAuditionChannel) {
                        ForEach(0..<track.envelope.channelCount, id: \.self) { channel in
                            Text("Channel \(channel + 1)").tag(channel)
                        }
                    }
                    .accessibilityIdentifier("alignment.waveforms.compareChannel")
                }
                Button(model.canStopAudition ? "Stop comparison" : "Compare Aligned Audio") {
                    model.canStopAudition ? model.stopAudition() : model.compareAlignedAtPlayhead()
                }
                .disabled(!model.canStopAudition && !model.canCompareAligned)
                .help("Listen to the reference on the left and this recording on the right, using saved timing.")
                .accessibilityIdentifier("alignment.waveforms.compare")
                AlignmentAnchorControls(model: model, track: track)
                }
            }
            if let point = model.waveformPickedPoint,
               point.source != model.selectedWaveformSource,
               let track = model.waveformTracks.first(where: { $0.id == point.source }) {
                Divider()
                Text("Picked point · \(track.name)").font(.caption.weight(.semibold))
                AlignmentAnchorControls(model: model, track: track)
            }
            if let revision = model.waveformMapRevision {
                Text("Map revision \(revision)")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("alignment.waveforms.revision")
            }
            if let row = model.selectedRow {
                let timing = model.selectedRecordingTimingState ?? row.state
                Divider()
                Text(timing.heading)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("ww.inspector.alignment.state")
                AlignmentTimingControls(model: model)
                DisclosureGroup("Timing evidence") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(timing.evidence)
                            .accessibilityIdentifier("ww.inspector.alignment.evidence")
                        Text(timing.basis ?? "No manual basis")
                            .accessibilityIdentifier("ww.inspector.alignment.basis")
                        if let details = timing.details { Text(details) }
                        if !timing.remedies.isEmpty {
                            Text("Available: \(timing.remedies.joined(separator: ", "))")
                        }
                        Text("Recorder-group rate: \(row.ratePPM.map(AlignmentPresentation.rateLabel) ?? "Not set")")
                            .accessibilityIdentifier("ww.inspector.alignment.rate")
                        Text("Recorder-group offset: \(row.offsetMilliseconds.map(AlignmentPresentation.offsetLabel) ?? "Not set")")
                            .accessibilityIdentifier("ww.inspector.alignment.offset")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.leading, 24)
            } else {
                Text("Select a recording to assign its speaker, choose a channel, or adjust timing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct NumericTimingSheet: View {
    @Bindable var model: EpisodeAlignmentModel
    @Environment(\.dismiss) private var dismiss
    @State private var rate: Double
    @State private var offset: Double

    init(model: EpisodeAlignmentModel) {
        self.model = model
        let initial = model.numericEditorDefaults
        _rate = State(initialValue: initial.ratePPM)
        _offset = State(initialValue: initial.offsetMilliseconds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Recording Segment Timing")
                .font(.title2.weight(.semibold))
            LabeledContent("Rate correction (ppm)") {
                TextField("Rate", value: $rate, format: .number.precision(.fractionLength(3)))
                    .frame(width: 140)
                    .accessibilityIdentifier("alignment.numeric.rate")
            }
            Text("Positive means this recorder clock runs slow.")
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("Offset (ms)") {
                TextField("Offset", value: $offset, format: .number.precision(.fractionLength(3)))
                    .frame(width: 140)
                    .accessibilityIdentifier("alignment.numeric.offset")
            }
            Text("Positive moves this recorder later on the aligned timeline.")
                .font(.caption)
                .foregroundStyle(.secondary)
            let previewEnd = max(60, model.selectedAnchors.last?.sourceSeconds ?? 60)
            let scale = 1 + rate / 1_000_000
            Text(
                "Preview: first \(AlignmentPresentation.formatTime(offset / 1_000)); " +
                "last \(AlignmentPresentation.formatTime(scale * previewEnd + offset / 1_000))."
            )
            .font(.caption)
            .accessibilityIdentifier("alignment.numeric.preview")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply") {
                    model.applyNumeric(ratePPM: rate, offsetMilliseconds: offset)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("alignment.numeric.apply")
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

private struct AnchorTimingSheet: View {
    @Bindable var model: EpisodeAlignmentModel
    @Environment(\.dismiss) private var dismiss
    @State private var anchors: [AlignmentAnchor]

    init(model: EpisodeAlignmentModel) {
        self.model = model
        _anchors = State(initialValue: model.anchorEditorDefaults)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Place Anchors")
                .font(.title2.weight(.semibold))
            Text("Edit the complete source/aligned anchor list. Untouched pairs are preserved.")
                .foregroundStyle(.secondary)
            ForEach(anchors.indices, id: \.self) { index in
                anchorRow(
                    "Anchor \(index + 1)",
                    source: $anchors[index].sourceSeconds,
                    aligned: $anchors[index].alignedSeconds,
                    identifier: index == 0 ? "first" : index == 1 ? "second" : "\(index + 1)"
                )
            }
            Button("Add Pair") {
                let last = anchors.last ?? AlignmentAnchor(sourceSeconds: 0, alignedSeconds: 0)
                anchors.append(AlignmentAnchor(
                    sourceSeconds: last.sourceSeconds + 1,
                    alignedSeconds: last.alignedSeconds + 1
                ))
            }
            .accessibilityIdentifier("alignment.anchors.addPair")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply") {
                    model.placeAnchors(anchors)
                    dismiss()
                }
                .disabled(anchors.count < 2)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("alignment.anchors.apply")
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private func anchorRow(
        _ title: String,
        source: Binding<Double>,
        aligned: Binding<Double>,
        identifier: String
    ) -> some View {
        HStack {
            Text(title).frame(width: 70, alignment: .leading)
            TextField("Source seconds", value: source, format: .number)
                .accessibilityIdentifier("alignment.anchors.\(identifier).source")
            TextField("Aligned seconds", value: aligned, format: .number)
                .accessibilityIdentifier("alignment.anchors.\(identifier).aligned")
        }
    }
}

/// Focused single-anchor editor (#219). The Anchors table is read-only because an inline editor inside
/// the clipped native table could not reliably take keyboard focus; this sheet is the keyboard path for
/// T-M2-02 and T-M2-03. Return applies one undoable edit, Escape cancels, and either way focus returns
/// to the anchor's row in the table.
private struct EditAnchorSheet: View {
    @Bindable var model: EpisodeAlignmentModel
    let anchorID: Int
    @Environment(\.dismiss) private var dismiss
    @FocusState private var alignedTimeFocused: Bool
    /// The field is bound to text, not to a `Double` through a formatter: a formatter-bound field only
    /// writes back when it resigns first responder, so Return would apply the pre-edit value (#219). The
    /// frame-exact value of record lives in `AnchorTimeEditing`, which the text only renders.
    @State private var editing: AnchorTimeEditing
    /// Set when Apply refuses the field's current text (#219 review finding 2), so the sheet stays open
    /// with an accessible error instead of silently dismissing over unparsed or stale input.
    @State private var showsInvalidTimeError = false

    init(model: EpisodeAlignmentModel, anchorID: Int) {
        self.model = model
        self.anchorID = anchorID
        let seconds = model.selectedAnchors.first { $0.id == anchorID }?.alignedSeconds ?? 0
        _editing = State(initialValue: AnchorTimeEditing(seconds: seconds))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Anchor")
                .font(.title2.weight(.semibold))
            LabeledContent("Source time") {
                Text(AlignmentPresentation.formatTime(anchor?.sourceSeconds ?? 0))
                    .accessibilityLabel("Source time")
                    .accessibilityValue(AlignmentPresentation.formatTime(anchor?.sourceSeconds ?? 0))
                    .accessibilityIdentifier("alignment.anchor.sourceTime")
            }
            LabeledContent("Group time") {
                Text(AlignmentPresentation.formatTime(anchor?.groupSeconds ?? 0))
                    .accessibilityLabel("Group time")
                    .accessibilityValue(AlignmentPresentation.formatTime(anchor?.groupSeconds ?? 0))
                    .accessibilityIdentifier("alignment.anchor.groupTime")
            }
            LabeledContent("Aligned time (seconds)") {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Aligned time", text: Binding(
                        get: { editing.text },
                        set: {
                            editing.typed($0)
                            showsInvalidTimeError = false
                        }
                    ))
                    .frame(width: 140)
                    .focused($alignedTimeFocused)
                    .accessibilityLabel("Aligned time")
                    .accessibilityIdentifier("alignment.anchor.alignedTime")
                    .onKeyPress(.upArrow) { nudge(by: 1) }
                    .onKeyPress(.downArrow) { nudge(by: -1) }
                    .onSubmit(apply)
                    if showsInvalidTimeError {
                        Text("Enter a valid number of seconds.")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .accessibilityLabel("Aligned time is invalid. Enter a valid number of seconds.")
                            .accessibilityIdentifier("alignment.anchor.alignedTimeError")
                    }
                }
            }
            Text("↑ and ↓ nudge by one output frame; hold Shift to nudge by 100 ms.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("alignment.anchor.nudgeHint")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("alignment.anchor.cancel")
                Button("Apply", action: apply)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("alignment.anchor.apply")
            }
        }
        .padding(20)
        .frame(width: 420)
        .task { await takeFocus() }
        .onDisappear { model.restoreAnchorFocus(to: anchorID) }
    }

    private var anchor: AlignmentAnchorRow? {
        model.selectedAnchors.first { $0.id == anchorID }
    }

    /// Return/Apply validates the field's current text first (#219 review finding 2): invalid or empty
    /// text keeps the sheet open with an accessible error and refocuses the field instead of dismissing
    /// over a stale or unparsed value. Otherwise it commits only a value the user actually changed: an
    /// untouched field (or one edited back to the anchor's own value) dismisses without an edit, leaving
    /// the anchor bit-identical.
    private func apply() {
        switch editing.apply() {
        case .invalid:
            showsInvalidTimeError = true
            alignedTimeFocused = true
        case .unchanged:
            showsInvalidTimeError = false
            dismiss()
        case .committed(let value):
            showsInvalidTimeError = false
            model.editAnchor(id: anchorID, alignedSeconds: value)
            dismiss()
        }
    }

    /// AppKit mounts the sheet's field editor a frame or two after the sheet appears, so request focus
    /// until it sticks rather than once on appear.
    private func takeFocus() async {
        for _ in 0..<40 {
            alignedTimeFocused = true
            try? await Task.sleep(for: .milliseconds(50))
            if alignedTimeFocused { return }
        }
    }

    private func nudge(by steps: Double) -> KeyPress.Result {
        guard editing.isParsable else { return .ignored }
        let shift = NSEvent.modifierFlags.contains(.shift)
        editing.nudge(steps: steps, step: shift ? 0.1 : model.alignedNudgeSeconds)
        return .handled
    }
}
