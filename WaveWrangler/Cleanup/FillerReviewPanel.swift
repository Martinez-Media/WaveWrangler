import AppKit
import SwiftUI
import WWCore

enum FillerReviewFilter: String, CaseIterable {
    case all = "All statuses"
    case pending = "Needs review"
    case reviewed = "Reviewed"
    case rejected = "Not a filler"
    case cut = "Cut"
    case inactive = "Inactive"
}

struct FillerReviewRow: Identifiable, Equatable {
    let id: UUID
    let speakerID: SpeakerID
    let speaker: String
    let phrase: String
    let status: String
    let category: FillerReviewFilter
    let start: Double
    let end: Double
    let issue: String?
    let cutID: UUID?

    var time: String { AlignmentPresentation.formatTime(start) }
    var duration: String { String(format: "%.2f s", end - start) }
}

struct FillerReviewInputs: Equatable {
    let media: EpisodeMediaInputs?
    let cleanup: EpisodeCleanup?
    let speakerNames: [SpeakerID: String]
}

extension EpisodeCleanupModel {
    var reviewRows: [FillerReviewRow] {
        // Cache hits must still subscribe views to readiness and identity changes.
        _ = plan
        _ = identities
        let generation = state.store.modelGeneration
        if let reviewRowsSnapshot, reviewRowsSnapshot.generation == generation { return reviewRowsSnapshot.rows }
        let inputs = FillerReviewInputs(media: episode.map { EpisodeMediaInputs($0, includingWorkingRange: true) },
            cleanup: episode?.cleanup,
            speakerNames: Dictionary(uniqueKeysWithValues: state.store.residentModel.speakers.map { ($0.id, $0.name) }))
        // Readiness and live identities also invalidate this snapshot through their setters.
        if let cached = reviewRowsSnapshot, cached.inputs == inputs {
            reviewRowsSnapshot = (generation, inputs, cached.rows)
            return cached.rows
        }
        let cutsByMarker = Dictionary(activeManualCuts.compactMap { cut -> (UUID, ManualEpisodeCut)? in
            cut.markerID.map { ($0, cut) }
        }, uniquingKeysWith: { first, _ in first })
        let rows = fillerReviews.map { review in
            let issue = fillerIssue(review)
            let cut = cutsByMarker[review.id]
            let category: FillerReviewFilter = issue != nil ? .inactive : cut != nil ? .cut
                : review.decision == .rejected ? .rejected : review.decision == .pending ? .pending : .reviewed
            return FillerReviewRow(id: review.id, speakerID: review.speaker,
                speaker: state.store.residentModel.speaker(review.speaker)?.name ?? "Removed speaker",
                phrase: review.detectedText ?? "Manual interval",
                status: category == .reviewed && review.isAdjusted ? "Adjusted" : category.rawValue,
                category: category, start: review.bounds.alignedStart, end: review.bounds.alignedEnd,
                issue: issue, cutID: cut?.id)
        }.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.speaker != $1.speaker { return $0.speaker.localizedStandardCompare($1.speaker) == .orderedAscending }
            return $0.id.uuidString < $1.id.uuidString
        }
        reviewRowsPreparationCount += 1
        reviewRowsSnapshot = (generation, inputs, rows)
        return rows
    }

    var selectedReviewRowID: UUID? { selectedFillerID ?? selectedManualCut?.markerID }

    func requestReviewRowFocus(_ id: UUID) {
        pendingReviewFocus = id
        Task { @MainActor [weak self] in
            guard let self, self.pendingReviewFocus == id else { return }
            self.focusReviewRow(id)
        }
    }

    func focusReviewRow(_ id: UUID) {
        pendingReviewFocus = nil
        guard let review = fillerReviews.first(where: { $0.id == id }) else {
            error = "This review is no longer available."
            return
        }
        listening.selectedTranscriptText = nil
        if let issue = fillerIssue(review) {
            selectFiller(id, reveal: false, movePlayhead: false)
            listening.selection = nil
            error = issue
            return
        }
        if let alignment = workspaceAlignment,
           let track = alignment.waveformTracks.first(where: { $0.id == review.primary.sourceID }) {
            alignment.selectWaveform(track)
            alignment.listening.collapsedRecorders.remove(track.group)
            alignment.listening.collapsedSpeakers.remove(review.speaker)
            alignment.requestedWaveformFocus = .init(source: track.id, speaker: review.speaker)
        }
        selectedSpeaker = review.speaker
        selectedWord = review.word
        error = nil
        if let cut = cut(for: review) {
            showManualCut(cut.id, expanded: true)
            zoomToManualCut(cut.id, zoomOutSteps: 3)
            seek(to: cutTimeline.editedTime(forAlignedTime: cut.alignedStart))
        } else {
            selectFiller(id)
            listening.selection = displayRange(start: review.bounds.alignedStart, end: review.bounds.alignedEnd)
            zoomToFiller(id, zoomOutSteps: 3)
        }
    }

    func autoCutReviewRow(_ id: UUID) {
        guard canEditManualCuts, canReviewFillers,
              let review = fillerReviews.first(where: { $0.id == id }) else {
            error = "Verify source access and accepted timing before cutting a review interval."
            return
        }
        if let issue = fillerIssue(review) { error = issue; return }
        guard cut(for: review) == nil else { error = "This review interval is already cut."; return }
        focusReviewRow(id)
        applyManualCut()
    }

    func auditionReviewRow(_ id: UUID) {
        pendingReviewFocus = nil
        guard canReviewFillers else {
            error = "Filler timing review is unavailable while the document is read-only, busy or unverified."
            return
        }
        focusReviewRow(id)
        guard let review = fillerReviews.first(where: { $0.id == id }), fillerIssue(review) == nil else { return }
        if let cut = cut(for: review) {
            auditionManualCut(cut.id, mode: .removed)
        } else {
            auditionFiller(id, context: 0)
        }
    }

    func resizedReviewBounds(_ id: UUID, expanding: Bool, seconds: Double = 0.01) -> FillerTimingBounds? {
        guard seconds.isFinite, seconds > 0, canReviewFillers,
              let review = fillerReviews.first(where: { $0.id == id }),
              fillerIssue(review) == nil else { return nil }
        let applied = cut(for: review)
        if applied != nil, !canEditManualCuts { return nil }
        let delta = expanding ? seconds : -seconds
        let start = applied?.alignedStart ?? review.bounds.alignedStart
        let end = applied?.alignedEnd ?? review.bounds.alignedEnd
        let stops = ManualEpisodeCut.expansionLimits(around: start...end, among: activeManualCuts, excluding: applied?.id)
        let lo = max(start - delta, stops.lowerBound)
        let hi = min(end + delta, stops.upperBound)
        guard lo != start || hi != end else { return nil }
        return mappedFillerBounds(review, start: lo, end: hi)
    }

    func resizeReviewInterval(_ id: UUID, expanding: Bool, seconds: Double = 0.01) {
        guard let bounds = resizedReviewBounds(id, expanding: expanding, seconds: seconds) else {
            error = "The interval cannot be resized beyond its supported source region or episode boundaries, or contracted to an empty interval."
            return
        }
        if selectedReviewRowID != id { focusReviewRow(id) }
        if let review = fillerReviews.first(where: { $0.id == id }), let cut = cut(for: review) {
            _ = adjustManualCut(cut, start: bounds.alignedStart, end: bounds.alignedEnd)
        } else {
            setFillerBounds(id, start: bounds.alignedStart, end: bounds.alignedEnd)
        }
    }
}

struct ReviewPanelSplitState: NSViewRepresentable {
    @Binding var height: Double

    func makeNSView(context: Context) -> MonitorView { MonitorView(height: $height) }
    func updateNSView(_ view: MonitorView, context: Context) { view.height = $height }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        var height: Binding<Double>
        private weak var splitView: NSSplitView?
        private var observation: NotificationObservation?
        private var restored = false
        private var restoreScheduled = false
        private var saveScheduled = false

        init(height: Binding<Double>) {
            self.height = height
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() } else { scheduleRestore() }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            scheduleRestore()
        }

        private func scheduleRestore() {
            guard window != nil, !restored, !restoreScheduled else { return }
            restoreScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                defer { self.restoreScheduled = false }
                guard self.window != nil, !self.restored else { return }
                var ancestor = self.superview
                while let view = ancestor {
                    if let split = view as? NSSplitView, !split.isVertical,
                       split.arrangedSubviews.count == 2,
                       split.bounds.height - split.dividerThickness > 64 {
                        self.splitView = split
                        self.observation = NotificationObservation(NotificationCenter.default.addObserver(
                            forName: NSSplitView.didResizeSubviewsNotification, object: split, queue: .main
                        ) { [weak self] _ in
                            MainActor.assumeIsolated { self?.scheduleSave() }
                        })
                        let available = split.bounds.height - split.dividerThickness
                        let height = min(max(140, self.height.wrappedValue), available - 64)
                        split.setPosition(available - height, ofDividerAt: 0)
                        self.restored = true
                        self.scheduleSave()
                        return
                    }
                    ancestor = view.superview
                }
            }
        }

        private func scheduleSave() {
            guard restored, !saveScheduled else { return }
            saveScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                defer { self.saveScheduled = false }
                guard self.window != nil, self.restored, let split = self.splitView else { return }
                let value = split.arrangedSubviews[1].frame.height
                if (140...1200).contains(value), abs(value - self.height.wrappedValue) > 0.5 {
                    self.height.wrappedValue = value
                }
            }
        }

        func stop() {
            observation = nil
            splitView = nil
            restored = false
        }
    }
}

struct FillerIntervalSizeControls: View {
    @Environment(\.wwTextSize) private var textSize
    @Bindable var model: EpisodeCleanupModel
    let reviewID: UUID
    var prefix = "ww.review.size"

    var body: some View {
        HStack(spacing: 2) {
            Button {
                model.resizeReviewInterval(reviewID, expanding: false)
            } label: {
                Image(systemName: "minus").frame(width: 12, height: 12)
            }
            .accessibilityLabel("Contract word interval")
            .disabled(model.resizedReviewBounds(reviewID, expanding: false) == nil)
            .help("Move both boundaries inward by 10 ms. Undo restores the previous interval.")
            .accessibilityIdentifier("\(prefix).contract")
            Button {
                model.resizeReviewInterval(reviewID, expanding: true)
            } label: {
                Image(systemName: "plus").frame(width: 12, height: 12)
            }
            .accessibilityLabel("Expand word interval")
            .disabled(model.resizedReviewBounds(reviewID, expanding: true) == nil)
            .help("Move both boundaries outward by 10 ms within supported audio. Undo restores the previous interval.")
            .accessibilityIdentifier("\(prefix).expand")
        }
        .labelStyle(.iconOnly)
        .controlSize(textSize.percent >= 150 ? .large : .small)
    }
}

private struct ReviewRowCell: View {
    let model: EpisodeCleanupModel
    let reviewID: UUID
    let text: String

    var body: some View {
        Button {
            // Embedded controls consume the table's primary action.
            if let event = NSApp.currentEvent,
               event.type == .leftMouseDown || event.type == .leftMouseUp,
               event.clickCount == 2 {
                model.auditionReviewRow(reviewID)
            } else {
                model.requestReviewRowFocus(reviewID)
            }
        } label: {
            Text(text).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Click to center and zoom this interval. Double-click to play its current segment.")
    }
}

struct FillerReviewPanel: View {
    @Environment(\.wwTextSize) private var textSize
    @Bindable var model: EpisodeCleanupModel
    var detached = false
    @State private var selection: UUID?
    @State private var showsFillerWords = false
    @State private var showsDetails = false
    @State private var detailSelection: UUID?

    private var scale: Double { textSize.pointSize(forBase: 1) }
    private var detailRow: FillerReviewRow? {
        rows.first { $0.id == detailSelection } ?? rows.first
    }

    private var rows: [FillerReviewRow] {
        let query = FillerWords.matchingText(model.reviewSearch)
        return model.reviewRows.filter {
            (model.reviewSpeakerFilter == nil || $0.speakerID == model.reviewSpeakerFilter)
                && (model.reviewStatusFilter == .all || $0.category == model.reviewStatusFilter)
                && (model.reviewSearch.isEmpty || $0.phrase.localizedStandardContains(model.reviewSearch)
                    || (!query.isEmpty && FillerWords.matchingText($0.phrase).localizedStandardContains(query))
                    || $0.speaker.localizedStandardContains(model.reviewSearch))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { heading; filters; Spacer(minLength: 0); closeButton }
                VStack(spacing: 6) {
                    HStack { heading; Spacer(); closeButton }
                    filters
                }
            }
            .padding(8)
            .controlSize(textSize.percent >= 150 ? .large : .small)
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .wwFont(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.bottom, 8)
                    .accessibilityIdentifier("ww.review.error")
            }
            Divider()
            Table(rows, selection: $selection) {
                TableColumn("Speaker") { row in
                    ReviewRowCell(model: model, reviewID: row.id, text: row.speaker)
                }.width(min: 70 * scale, ideal: 80 * scale, max: 160 * scale)
                TableColumn("Phrase") { row in
                    ReviewRowCell(model: model, reviewID: row.id, text: row.phrase)
                        .accessibilityIdentifier("ww.cleanup.filler.review.\(row.id)")
                }.width(min: 70 * scale, ideal: 120 * scale)
                TableColumn("Status") { row in
                    ReviewRowCell(model: model, reviewID: row.id, text: row.status)
                        .foregroundStyle(row.issue == nil ? Color.primary : .orange)
                        .help(row.issue ?? row.status)
                }.width(min: 100 * scale, ideal: 110 * scale, max: 180 * scale)
                TableColumn(model.workspaceAlignment?.audioEditor.hasArrangement == true ? "Program time" : "Aligned time") { row in
                    let time = model.workspaceAlignment?.audioEditor.hasArrangement == true
                        ? AlignmentPresentation.formatTime(model.cutTimeline.editedTime(forAlignedTime: row.start)) : row.time
                    ReviewRowCell(model: model, reviewID: row.id,
                        text: time).monospacedDigit()
                }.width(min: 110 * scale, ideal: 120 * scale, max: 160 * scale)
                TableColumn("Length") { row in
                    ReviewRowCell(model: model, reviewID: row.id, text: row.duration).monospacedDigit()
                }.width(min: 60 * scale, ideal: 65 * scale, max: 95 * scale)
                TableColumn("Adjust") { row in
                    FillerIntervalSizeControls(model: model, reviewID: row.id, prefix: "ww.review.size.\(row.id)")
                }.width(65 * scale)
                TableColumn("Cut") { row in
                    if let cut = row.cutID {
                        Button("Restore", systemImage: "arrow.uturn.backward") { model.restoreManualCut(cut) }
                            .disabled(!model.canEditManualCuts)
                            .accessibilityIdentifier("ww.review.restore.\(row.id)")
                    } else {
                        Button("Auto Cut", systemImage: "scissors") { model.autoCutReviewRow(row.id) }
                            .disabled(row.issue != nil || !model.canEditManualCuts || !model.canReviewFillers)
                            .help(row.issue ?? "Cut this row's current interval across every aligned track. Originals stay unchanged; Undo restores the audio.")
                            .accessibilityIdentifier("ww.review.cut.\(row.id)")
                    }
                }.width(min: 90 * scale, ideal: 100 * scale, max: 140 * scale)
            }
            .controlSize(textSize.percent >= 150 ? .large : .small)
            .contextMenu(forSelectionType: UUID.self) { selection in
                if let id = selection.first {
                    Button("Center on waveform") { model.requestReviewRowFocus(id) }
                }
            } primaryAction: { selection in
                if let id = selection.first { model.auditionReviewRow(id) }
            }
            .accessibilityIdentifier("ww.review.table")
            .accessibilityLabel("Transcript and filler reviews")
            .overlay {
                ReviewPlaybackIndicator(rows: rows, alignedTime: model.reviewPlaybackAlignedTime)
                    .allowsHitTesting(false)
            }
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView("No matching reviews", systemImage: "text.bubble",
                        description: Text(model.reviewRows.isEmpty
                            ? "Find fillers in the saved transcript or mark a missed interval."
                            : "Change the phrase, speaker, or status filter."))
                        .allowsHitTesting(false)
                }
            }
            Divider()
            ScrollView(.horizontal) {
                HStack {
                Button("Find Filler Candidates") { model.proposeFillers() }
                    .disabled(!model.canReviewFillers)
                    .help("Refresh pending suggestions using the current filler words. Existing judgments and cuts are retained; no audio is read or cut.")
                    .accessibilityIdentifier("ww.review.findFillers")
                Button("Filler Words…") { showsFillerWords = true }
                    .accessibilityIdentifier("ww.review.fillerWords")
                    .popover(isPresented: $showsFillerWords) {
                        ReviewFillerWordsSettings(store: model.state.store, episodeID: model.episodeID)
                    }
                Button("Mark missed filler") { model.markMissedFiller() }.disabled(!model.canReviewFillers)
                Button("Review Details…") {
                    detailSelection = rows.first { $0.id == selection }?.id ?? rows.first?.id
                    showsDetails = true
                }
                    .disabled(rows.isEmpty)
                    .help("Read the selected review's full phrase, status and exact times, or the first review if none is selected.")
                    .accessibilityIdentifier("ww.review.details")
                    .popover(isPresented: $showsDetails) {
                        if let row = detailRow { reviewDetails(row) }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .controlSize(textSize.percent >= 150 ? .large : .small)
            .padding(6)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ww.review.panel")
        .onAppear { selection = model.selectedReviewRowID }
        .onChange(of: selection) { _, id in
            if let id, id != model.selectedReviewRowID { model.requestReviewRowFocus(id) }
        }
        .onChange(of: model.selectedReviewRowID) { _, id in selection = id }
    }

    private var heading: some View {
        HStack(spacing: 6) {
            Text("Transcript & Review").wwFont(.headline)
            Text("\(rows.count) of \(model.reviewRows.count)").wwFont(.caption).foregroundStyle(.secondary)
        }
    }

    private var filters: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { search; speakerFilter; statusFilter }
            VStack(alignment: .leading, spacing: 6) {
                search
                HStack { speakerFilter; statusFilter }
            }
        }
    }

    private var search: some View {
        TextField("Filter phrases or speakers", text: $model.reviewSearch)
            .textFieldStyle(.roundedBorder).frame(minWidth: 100, maxWidth: 240)
            .accessibilityIdentifier("ww.review.search")
    }

    private var speakerFilter: some View {
        Picker("Speaker", selection: $model.reviewSpeakerFilter) {
            Text("All speakers").tag(Optional<SpeakerID>.none)
            ForEach(model.state.store.residentModel.speakers) { speaker in
                Text(speaker.name).tag(Optional(speaker.id))
            }
        }
        .labelsHidden().accessibilityIdentifier("ww.review.speaker")
    }

    private var statusFilter: some View {
        Picker("Status", selection: $model.reviewStatusFilter) {
            ForEach(FillerReviewFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden().accessibilityIdentifier("ww.review.status")
    }

    private func reviewDetails(_ row: FillerReviewRow) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Review Details").wwFont(.headline).accessibilityAddTraits(.isHeader)
                Picker("Review interval", selection: $detailSelection) {
                    ForEach(rows) { candidate in
                        Text("\(candidate.speaker): \(candidate.phrase), \(candidate.time)")
                            .tag(Optional(candidate.id))
                    }
                }
                .accessibilityLabel("Review interval")
                .accessibilityIdentifier("ww.review.details.interval")
                detail("Speaker", row.speaker)
                detail("Phrase", row.phrase)
                detail("Status", row.status)
                detail("Aligned time", row.time)
                if model.workspaceAlignment?.audioEditor.hasArrangement == true {
                    detail("Program time", AlignmentPresentation.formatTime(
                        model.cutTimeline.editedTime(forAlignedTime: row.start)))
                }
                detail("End time (aligned)", AlignmentPresentation.formatTime(row.end))
                detail("Length", row.duration)
                if let issue = row.issue { detail("Recovery", issue) }
                Text("Select to center and zoom; double-click to play. Auto Cut uses the current boundaries on all tracks.")
                    .wwFont(.caption)
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
        }
        .frame(width: 420, height: 340)
        .accessibilityIdentifier("ww.review.details.content")
    }

    private func detail(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).wwFont(.caption).foregroundStyle(.secondary)
            Text(value).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var closeButton: some View {
        Button(detached ? "Close review window" : "Hide review panel", systemImage: "xmark") {
            if detached { model.state.reviewPresentation.closeDetached() }
            else { model.state.reviewPanelPresented = false }
        }
            .labelStyle(.iconOnly).accessibilityIdentifier("ww.review.close")
    }

}
