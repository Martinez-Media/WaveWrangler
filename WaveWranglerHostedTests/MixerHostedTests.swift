import AppKit
import AVFAudio
import Foundation
import SwiftUI
import Synchronization
import Testing
import WWCore
import WWMix
import WWPersistence
@testable import WaveWrangler

final class SaveWorkerGate: PublicationHooks {
    private struct State {
        var entered = false
        var timedOut = false
        var ranOnMainThread = false
    }
    private let state = Mutex(State())
    private let release = DispatchSemaphore(value: 0)

    var entered: Bool { state.withLock { $0.entered } }
    var timedOut: Bool { state.withLock { $0.timedOut } }
    var ranOnMainThread: Bool { state.withLock { $0.ranOnMainThread } }

    func pauseOnce() {
        let shouldPause = state.withLock {
            guard !$0.entered else { return false }
            $0.entered = true
            $0.ranOnMainThread = Thread.isMainThread
            return true
        }
        guard shouldPause else { return }
        let result = release.wait(timeout: .now() + 10)
        state.withLock { $0.timedOut = result == .timedOut }
    }

    func reached(_ boundary: PublicationBoundary) throws {
        if boundary == .candidateValidated { pauseOnce() }
    }

    func resume() { release.signal() }
}

@MainActor
@Suite("Document-bound mixer integration (synthetic and Apple units)", .serialized)
struct MixerHostedTests {
    @Test func backgroundDocumentDataWithoutSnapshotRefusesLiveModelAccess() async throws {
        let document = ShowDocument()
        defer { document.close() }
        let model = document.store.residentModel
        let mainThreadData = try document.data(ofType: DocumentTypes.show)
        #expect(try ShowPackageCoder().decode(mainThreadData).payload == model)
        do {
            _ = try await Task.detached {
                try document.data(ofType: DocumentTypes.show)
            }.value
            Issue.record("Background document data must require a captured save snapshot.")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteUnknown)
        }
        do {
            _ = try await Task.detached {
                _ = try document.fileWrapper(ofType: DocumentTypes.show)
            }.value
            Issue.record("Background document wrappers must require a captured save snapshot.")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteUnknown)
        }
    }

    @Test(arguments: [false, true])
    func backgroundDocumentDataUsesCapturedSaveInsteadOfLaterEdits(autosaveEnabled: Bool) async throws {
        let preference = PersistenceEnvironment.autosaveGate.preference
        PersistenceEnvironment.autosaveGate.preference = AutosavePreference(enabled: autosaveEnabled, delaySeconds: 30)
        defer { PersistenceEnvironment.autosaveGate.preference = preference }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WW-SaveSnapshot-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Synthetic.wwshow")
        let original = ShowDocumentModel.untitled()
        try LocalFileOperations().writeNew(
            ShowCatalogCoder().encode(ShowCatalog(original), revision: 1), to: url)
        let document = try #require(NSDocumentController.shared.makeDocument(
            withContentsOf: url, ofType: DocumentTypes.show) as? ShowDocument)
        NSDocumentController.shared.addDocument(document)
        defer { document.close() }
        let undo = try #require(document.undoManager)
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.groupsByEvent = false
        defer { undo.groupsByEvent = true }
        try #require(document.store.apply("Rename before save") { model throws(DomainError) in
            try model.renamingShow(to: "Snapshot before save")
        })
        let captured = document.store.residentModel
        try await wait { document.isDocumentEdited }
        let gate = SaveWorkerGate()
        let previousHooks = ShowDocument.debugPublicationHooks
        ShowDocument.debugPublicationHooks = gate
        defer {
            gate.resume()
            ShowDocument.debugPublicationHooks = previousHooks
        }
        let saving = Task { try await save(document) }
        try await wait { gate.entered }
        let workerIsMain = gate.ranOnMainThread
        #expect(!workerIsMain)
        try #require(document.store.apply("Rename during save") { model throws(DomainError) in
            try model.renamingShow(to: "Later edit")
        })
        try #require(document.store.apply("Rename again during save") { model throws(DomainError) in
            try model.renamingShow(to: "Second later edit")
        })
        let data = try await Task.detached {
            let data = try document.data(ofType: DocumentTypes.show)
            let wrapper = try document.fileWrapper(ofType: DocumentTypes.show)
            try #require(wrapper.isDirectory && wrapper.fileWrappers?[ShowPackage.manifestName] != nil)
            return data
        }.value
        #expect(try ShowPackageCoder().decode(data).payload == captured)
        gate.resume()
        try await saving.value
        let verified = document.verifiedModel
        let edited = document.hasUnsavedModelChanges
        #expect(verified == captured && edited)
        #expect(try LocalFileOperations().read(url) == data)
        let currentTitle = document.store.residentModel.show.title
        #expect(currentTitle == "Second later edit")
        undo.undo()
        let firstUndoTitle = document.store.residentModel.show.title
        let firstUndoEdited = document.isDocumentEdited
        #expect(firstUndoTitle == "Later edit" && firstUndoEdited)
        undo.undo()
        let secondUndoMatchesSaved = document.store.residentModel == captured
        let secondUndoEdited = document.isDocumentEdited
        #expect(secondUndoMatchesSaved && !secondUndoEdited)
        undo.redo()
        let redoTitle = document.store.residentModel.show.title
        let redoEdited = document.isDocumentEdited
        #expect(redoTitle == "Later edit" && redoEdited)
    }

    @Test func stoppingAFailedTransportDoesNotMakeItsGraphReusable() async throws {
        let f = try await ready(durationSeconds: 4)
        defer { f.close() }
        _ = try await f.model.mixer.prepare(programFrames: 0..<48_000)
        let failed = try #require(f.model.mixer.processor)
        f.model.mixer.fail(MixerFailure.incompletePCM)
        f.model.mixer.stop()
        let startup = ProductionPlaybackStartup()
        _ = try await f.model.mixer.prepare(programFrames: 0..<48_000, startup: startup)
        #expect(f.model.mixer.processor !== failed && !startup.snapshot.reusedProcessor)
    }

    @Test func sourceAndMixScheduleTheSameRangeBeforeAndAfterACut() async throws {
        let f = try await ready(durationSeconds: 12)
        defer { f.close() }
        f.model.ensureWaveformOverview()
        try await wait { !f.model.isLoadingOverview && !f.model.waveformOverviewTracks.isEmpty }
        let episode = try #require(f.document.store.residentModel.episode(f.model.episodeID))
        let revision = try #require(episode.alignment?.acceptedRevision)
        for pass in 0..<3 {
            if pass == 2 {
                let cut = ManualEpisodeCut(alignmentRevision: revision, startFrame: 48_000, endFrame: 96_000)
                try #require(f.document.store.apply("Cut playback fixture", { model throws(DomainError) in
                    try model.settingCleanup(EpisodeCleanup(manualCuts: [cut]), in: episode.id)
                }))
                f.model.synchronizeCuts()
                try await wait { f.model.hasUsableWaveformPresentation }
            }
            for mix in [false, true] {
                if mix { f.model.playProductionMix(interval: 0...8, repeating: false) }
                else { f.model.playEnabledTracks(interval: 0...8, repeatInterval: false) }
                try await wait(f.model.lastError ?? f.model.auditionLabel) {
                    f.model.isAuditioning || f.model.lastError != nil
                }
                let failure = f.model.lastError
                try #require(failure == nil)
                let snapshot = try #require(mix ? f.model.mixer.playbackDiagnosticsForTesting?.startup?.snapshot
                    : f.model.sourceStartupForTesting)
                let scheduled = try #require(snapshot.elapsed)
                let lead = try #require(snapshot.lead)
                let clockStart = f.model.playbackClockForTesting?.startSeconds
                #expect(clockStart == 0)
                print("PLAY_START mix=\(mix) pass=\(pass) scheduled=\(scheduled) lead=\(lead) stages=\(snapshot.stages)")
                f.model.stopAudition()
            }
        }
    }

    @Test func preparedProgramReusesCompositionButRefusesAnInterveningCut() async throws {
        let f = try await ready(durationSeconds: 8)
        defer { f.close() }
        let model = f.document.store.residentModel
        let episode = try #require(model.episode(f.model.episodeID))
        let revision = try #require(episode.alignment?.acceptedRevision)
        let program = try await f.runtime.playbackProgram(model: model, episode: episode.id)
        let before = await f.runtime.programCompositionCount
        _ = try await f.model.mixer.prepare(programFrames: 0..<48_000, program: program)
        let after = await f.runtime.programCompositionCount
        #expect(before == after)
        let cut = ManualEpisodeCut(alignmentRevision: revision, startFrame: 48_000, endFrame: 96_000)
        let edited = try model.settingCleanup(EpisodeCleanup(manualCuts: [cut]), in: episode.id)
        await #expect(throws: MixerFailure.staleDependencies) {
            try await f.runtime.mixerRecipe(model: edited, episode: episode.id, programFrames: 0..<48_000,
                                            program: program)
        }
    }

    @Test func stoppingDuringFirstTileCancelsAndJoinsThePrefetch() async throws {
        let f = try await ready(durationSeconds: 8)
        defer { f.close() }
        try insert(try appleSlot(), into: f)
        try await save(f.document)
        f.model.load()
        let entered = Mutex(false), canceled = Mutex(false)
        await f.runtime.setProductionPrefetchHookForTesting {
            entered.withLock { $0 = true }
            do { try await Task.sleep(for: .seconds(3)) }
            catch is CancellationError {
                canceled.withLock { $0 = true }
                throw CancellationError()
            }
        }
        f.model.playProductionMix(interval: 1.25...4, repeating: false)
        try await wait { entered.withLock { $0 } || f.model.lastError != nil }
        try #require(entered.withLock { $0 })
        f.model.stopAudition()
        try await f.runtime.productionRetirements.wait()
        let clock = f.model.playbackClockForTesting?.startSeconds
        let pending = f.model.mixer.pendingStateOperations
        #expect(canceled.withLock { $0 } && clock == nil && pending == 0)
        await f.runtime.setProductionPrefetchHookForTesting(nil)
        f.model.playProductionMix(interval: 1.25...4, repeating: false)
        try await wait { f.model.isAuditioning || f.model.lastError != nil }
        let retry = f.model.playbackClockForTesting?.startSeconds
        #expect(retry == 1.25)
        f.model.stopAudition()
        try await f.runtime.productionRetirements.wait()
    }

    @Test func productionStartsWithAnInsertAcrossSuccessiveCuts() async throws {
        let f = try await ready(durationSeconds: 12)
        defer { f.close() }
        let window = owner(f)
        defer { withExtendedLifetime(window) {} }
        try insert(try appleSlot(), into: f)
        try await save(f.document)
        f.model.load()
        let episode = try #require(f.document.store.residentModel.episode(f.model.episodeID))
        let revision = try #require(episode.alignment?.acceptedRevision)
        var cuts: [ManualEpisodeCut] = []
        for pass in 0...3 {
            if pass > 0 {
                let frame = Int64(pass) * 48_000 + 12_000
                cuts.append(ManualEpisodeCut(alignmentRevision: revision, startFrame: frame, endFrame: frame + 6_000))
                let cleanup = EpisodeCleanup(manualCuts: cuts)
                try #require(f.document.store.apply("Cut", { model throws(DomainError) in
                    try model.settingCleanup(cleanup, in: episode.id)
                }))
                f.model.load()
            }
            f.model.playProductionMix(interval: 0...8, repeating: false)
            try await wait(f.model.lastError ?? f.model.auditionLabel) {
                f.model.isAuditioning || f.model.lastError != nil
            }
            let failure = f.model.lastError
            try #require(failure == nil)
            let snapshot = try #require(f.model.mixer.playbackDiagnosticsForTesting?.startup?.snapshot)
            let elapsed = try #require(snapshot.elapsed)
            let cutCount = f.model.mixer.processor?.recipe.dependencies.manualCuts.count
            #expect(cutCount == pass)
            #expect(snapshot.transferredChain == (pass > 0))
            if pass > 0 {
                #expect(snapshot.cachedWindows >= min(2, pass))
                #expect(snapshot.stages[.prefetch] == nil)
            }
            print("INSERT_CUT pass=\(pass) scheduled=\(elapsed) transfer=\(snapshot.transferredChain) cached=\(snapshot.cachedWindows) stages=\(snapshot.stages)")
            f.model.stopAudition()
            try await f.runtime.productionRetirements.wait()
        }
    }

    @Test func productionRestartMeasuresColdAndRepeatedStarts() async throws {
        let f = try await ready(durationSeconds: 12)
        defer { f.close() }
        try insert(try appleSlot(), into: f)
        try await save(f.document)
        f.model.load()
        var firstProcessor: MixerProcessor?
        var firstRevision: UInt64?
        for pass in 0..<2 {
            let start = ContinuousClock.now
            f.model.playProductionMix(interval: 0...8, repeating: false)
            try await wait(f.model.lastError ?? f.model.auditionLabel) {
                f.model.isAuditioning || f.model.lastError != nil
            }
            try #require(f.model.lastError == nil)
            let diagnostics = try #require(f.model.mixer.playbackDiagnosticsForTesting)
            let startup = try #require(diagnostics.startup?.snapshot)
            let elapsed = try #require(startup.elapsed)
            if pass == 0 {
                firstProcessor = f.model.mixer.processor
                firstRevision = f.model.mixer.instanceRevision
                #expect(!startup.reusedProcessor && !startup.transferredChain)
                #expect(startup.stages[.prefetch] != nil && startup.cachedWindows == 1)
            } else {
                #expect(startup.reusedProcessor && startup.cachedWindows >= 2)
                #expect(f.model.mixer.processor === firstProcessor && f.model.mixer.instanceRevision == firstRevision)
                #expect(startup.stages[.recipe] == nil)
                #expect(elapsed < .seconds(1), "A warm synthetic restart must not take seconds.")
            }
            print("PRODUCTION_START pass=\(pass) scheduled=\(elapsed) observed=\(start.duration(to: .now)) warm=\(startup.reusedProcessor) cached=\(startup.cachedWindows) stages=\(startup.stages)")
            f.model.stopAudition()
        }
        f.model.playProductionMix(interval: 0...0.5, repeating: false)
        try await wait(f.model.lastError ?? f.model.auditionLabel) { !f.model.canStopAudition }
        try #require(f.model.lastError == nil)
        let finishedProcessor = try #require(f.model.mixer.processor)
        #expect(finishedProcessor !== firstProcessor, "A changed frozen range requires a new recipe.")
        f.model.playProductionMix(interval: 0...0.5, repeating: false)
        try await wait(f.model.lastError ?? f.model.auditionLabel) { f.model.isAuditioning || f.model.lastError != nil }
        #expect(f.model.lastError == nil && f.model.mixer.processor === finishedProcessor,
                "Natural completion must be restartable without reloading Audio Units.")
        try await wait(f.model.lastError ?? f.model.auditionLabel) { !f.model.canStopAudition }
        #expect(f.model.lastError == nil && f.model.waveformPlayheadSeconds == 0.5)
    }

    @Test func sourceGainChangesKeepTheTransportClock() async throws {
        let f = try await ready(durationSeconds: 12)
        defer { f.close() }
        let presentation = owner(f).state.mixerPresentation
        let reference = try #require(f.document.store.residentModel.episode(f.model.episodeID)?.speakerAssignments.first?.primary)
        f.model.playEnabledTracks(interval: 0...10, repeatInterval: false)
        try await wait { f.model.isAuditioning && f.model.playbackClockForTesting != nil }
        let clock = try #require(f.model.playbackClockForTesting)
        for gain in [24.0, -12, -96, 0] {
            try #require(f.document.store.setRecordingInputGain(gain, reference: reference, in: f.model.episodeID))
            try await Task.sleep(for: .milliseconds(150))
            let current = try #require(f.model.playbackClockForTesting)
            let playing = f.model.isAuditioning
            let error = presentation.error
            #expect(playing && error == nil)
            #expect(current.startedAt == clock.startedAt && current.playhead() >= clock.playhead())
        }
        f.model.stopAudition()
    }

    @Test func liveGainAndBypassKeepProcessorAndEditorAndCapturePreservesBypass() async throws {
        let f = try await ready(durationSeconds: 12)
        defer { f.close() }
        let presentation = owner(f).state.mixerPresentation
        let slot = try appleSlot()
        try insert(slot, into: f)
        try await save(f.document)
        f.model.load()
        f.model.playProductionMix(interval: 0...10)
        try await wait { f.model.isAuditioning || f.model.lastError != nil }
        try #require(f.model.isAuditioning)
        presentation.openEditor(slot, generic: true)
        try await wait { (presentation.editorWindow != nil && !f.document.mixerTransactions.isBusy) || presentation.error != nil }
        try #require(presentation.error == nil)
        let processor = try #require(f.model.mixer.processor)
        let editor = try #require(presentation.editorWindow)
        let revision = f.model.mixer.instanceRevision
        let clock = try #require(f.model.playbackClockForTesting)
        let reference = try #require(f.document.store.residentModel.episode(f.model.episodeID)?.speakerAssignments.first?.primary)
        try #require(f.document.store.setRecordingInputGain(6, reference: reference, in: f.model.episodeID))
        presentation.setFader(-6, bus: .master)
        for bypassed in [true, false, true] {
            presentation.changeInserts(.master, action: "Bypass Audio Unit", replacingInstances: false) { slots in
                var result = slots
                result[0].bypassed = bypassed
                return result
            }
            try await wait { presentation.mix.master.inserts.first?.bypassed == bypassed
                && !f.document.mixerTransactions.isBusy }
            try await f.model.mixer.synchronizeControls()
            let playing = f.model.isAuditioning
            let error = presentation.error
            #expect(playing && error == nil)
            #expect(f.model.mixer.processor === processor && f.model.mixer.instanceRevision == revision)
            #expect(presentation.editorWindow === editor)
            #expect(f.model.playbackClockForTesting?.startedAt == clock.startedAt)
        }
        let parameter = try #require(try await processor.parameters(slot: slot.id).first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 1000
        })
        try await processor.setParameter(slot: slot.id, address: parameter.address, value: 1000)
        try await save(f.document)
        let savedBypass = f.document.verifiedModel?.episode(f.model.episodeID)?.mix?.master.inserts.first?.bypassed
        #expect(savedBypass == true, "Capturing a native editor must not overwrite live host bypass.")
        presentation.requestCloseEditor()
        try await wait { presentation.editorWindow == nil && !f.document.mixerTransactions.isBusy }
        f.model.stopAudition()
        f.document.undoManager?.undo()
        f.document.undoManager?.redo()
        try await wait {
            f.document.store.residentModel.episode(f.model.episodeID) != nil
                && !f.model.isWorking && !f.document.mixerTransactions.isBusy
        }
        let restoredBypass = presentation.mix.master.inserts.first?.bypassed
        #expect(restoredBypass == true)
    }

    @Test func sourceMetersFollowHeardBuffersGainsAndCancellationWithoutReadingAhead() throws {
        let first = SourceID(), second = SourceID(), speaker = SpeakerID()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        func buffer(_ value: Float) throws -> AVAudioPCMBuffer {
            let result = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9_600))
            result.frameLength = 9_600
            let samples = try #require(result.floatChannelData?.pointee)
            samples.initialize(repeating: value, count: 9_600)
            return result
        }
        var meters = AlignmentSourceMetering()
        meters.speakers = [speaker: [first]]
        meters.gains = [first: 0.5, second: 0.5]
        meters.append([first: try buffer(0.5), second: try buffer(-0.5)], firstFrame: -9_600)
        meters.append([first: try buffer(2), second: try buffer(0)], firstFrame: 0)
        let unheard = meters.read(through: -9_600)
        #expect(unheard.levels.isEmpty)
        let heard = meters.read(through: -4_800)
        let strip = try #require(heard.levels[.speaker(speaker)]?.first)
        #expect(abs(strip.peakDB - 20 * log10(0.25)) < 0.001)
        #expect(abs(strip.rmsDB - strip.peakDB) < 0.001)
        #expect(heard.levels[.master]?.allSatisfy { $0.rmsDB == -.infinity } == true,
                "The source sum must measure phase cancellation, not sum source meter magnitudes.")
        #expect(!strip.clipped, "An unheard loud buffer must not appear on the meters.")
        #expect(meters.bufferedWindowCount == 2)
        meters.resetPeaks(for: .speaker(speaker))
        let reset = meters.read(through: -4_800)
        #expect(reset.levels[.speaker(speaker)]?.first?.heldPeakDB == -.infinity)
        meters.gains = [:]
        let muted = meters.read(through: 19_200)
        #expect(muted.levels[.master]?.allSatisfy { $0.rmsDB == -.infinity } == true)
        #expect(muted.levels[.speaker(speaker)]?.first?.rmsDB == -.infinity)
        #expect(meters.bufferedWindowCount == 0)
        meters = AlignmentSourceMetering()
        #expect(meters.read(through: 0).levels.isEmpty)
    }

    @Test func sourceListeningPublishesMetersAndLeavesOnlyActiveMixerControlsEditable() async throws {
        let f = try await ready()
        defer { f.close() }
        let owner = owner(f), presentation = owner.state.mixerPresentation
        let before = f.document.store.residentModel
        f.model.setTrack(f.target, enabled: true)
        f.model.setSoloed(true, scope: .source(f.target))
        f.model.playTransport(interval: 0...2)
        #expect(f.model.activePreview == .solo && !f.model.isSourceTimePreview)
        defer { f.model.stopAudition() }
        try await wait(f.model.lastError ?? f.model.auditionLabel) {
            f.model.sourceConsoleMeters.levels[.master]?.contains { $0.peakDB > -60 } == true
                || f.model.lastError != nil
        }
        try #require(f.model.lastError == nil)
        let levels = presentation.consoleMeters.levels
        let productionEditable = presentation.canEditMix
        let recordingEditable = presentation.canEdit
        let active = presentation.metersPlaying
        #expect(!productionEditable && recordingEditable && active)
        let speakerLevels = levels.filter { if case .speaker = $0.key { return true }; return false }
        #expect(speakerLevels.values.contains { $0.contains { $0.peakDB > -60 } })
        presentation.setFader(-12, bus: .master)
        let after = f.document.store.residentModel
        #expect(after == before)
        f.model.stopAudition()
        let stopped = presentation.consoleMeters.levels
        #expect(stopped.isEmpty)
        let restored = presentation.canEditMix
        #expect(restored)
        f.model.setSoloed(false, scope: .source(f.target))
        f.model.listening.selection = 0...0.5
        f.model.playSelection()
        #expect(f.model.hasProductionPlayback)
        try await wait { !f.model.canStopAudition }
        #expect(f.model.productionPlayheadSeconds == 0.5)
    }

    @Test func trackScrollerPersistsOnlyWhenStripsOverflow() async throws {
        let state = MixerTrackScrollState()
        let host = HostedTimelineWindow(width: 500, height: 300, content:
            MixerTrackScrollView(state: state, contentWidth: 900) {
                Color.clear.frame(width: 900, height: 200)
            }.frame(width: 500))
        defer { host.close() }
        try await host.settle()
        let scroll = try #require(host.descendants.compactMap { $0 as? NSScrollView }.first {
            $0.accessibilityIdentifier() == "ww.mixer.speakers"
        })
        #expect(state.overflows)
        #expect(scroll.documentVisibleRect.width < 900)
        state.scroll(to: 200)
        #expect(scroll.documentVisibleRect.minX > 0)
        #expect(state.offset == 200)
        host.view.rootView = MixerTrackScrollView(state: state, contentWidth: 200) {
            Color.clear.frame(width: 200, height: 200)
        }.frame(width: 500)
        try await host.settle()
        #expect(!state.overflows && state.offset == 0)
    }

    @Test func nativeEditorFitsAspectAndResizesWithoutPluginWindowConstraints() throws {
        let editor = NSViewController()
        editor.view = NSView(frame: NSRect(x: 0, y: 0, width: 740, height: 870))
        editor.preferredContentSize = editor.view.frame.size
        editor.view.widthAnchor.constraint(equalToConstant: 740).isActive = true
        editor.view.heightAnchor.constraint(equalToConstant: 870).isActive = true
        let host = MixerNativeEditorHost(editor: editor)
        let window = EpisodeAuxiliaryWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .resizable]
        defer { window.close() }
        host.configure(window, available: NSSize(width: 1200, height: 800))
        let initial = try #require(window.contentView?.frame.size)
        #expect(abs(initial.width / initial.height - 740.0 / 870.0) < 0.001)
        #expect(initial.height <= 800 && initial.width < 740)
        #expect(window.contentAspectRatio == NSSize(width: 740, height: 870))
        window.setContentSize(NSSize(width: 370, height: 435))
        host.view.layoutSubtreeIfNeeded()
        let resized = try #require(window.contentView?.frame.size)
        #expect(abs(resized.width - 370) < 1 && abs(resized.height - 435) < 1)
        let canvas = try #require(host.scrollView.documentView)
        #expect(abs(canvas.frame.height - 435) < 1)
        #expect(canvas.bounds.size == NSSize(width: 740, height: 870))
        #expect(editor.view.frame.size == NSSize(width: 740, height: 870))
    }

    @Test func tallNativeEditorFitsWidthAndScrollsToItsBottom() throws {
        let editor = NSViewController()
        editor.view = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 2400))
        editor.preferredContentSize = editor.view.frame.size
        let host = MixerNativeEditorHost(editor: editor)
        let window = EpisodeAuxiliaryWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .resizable]
        defer { window.close() }
        host.configure(window, available: NSSize(width: 1000, height: 700))
        host.view.layoutSubtreeIfNeeded()
        let size = try #require(window.contentView?.frame.size)
        #expect(size == NSSize(width: 600, height: 700))
        #expect(window.contentAspectRatio == .zero)
        let canvas = try #require(host.scrollView.documentView)
        #expect(canvas.frame.height == 2400)
        #expect(host.scrollView.hasVerticalScroller && !host.scrollView.hasHorizontalScroller)
        canvas.scroll(NSPoint(x: 0, y: 1700))
        let bottom = host.scrollView.documentVisibleRect.maxY
        #expect(abs(bottom - 2400) < 1)
        window.setContentSize(NSSize(width: 400, height: 700))
        host.view.needsLayout = true
        host.view.layoutSubtreeIfNeeded()
        #expect(abs(canvas.frame.height - 1600) < 1)
        #expect(canvas.bounds.height == 2400)
    }

    @Test func nativeEditorUsesItsFrameWhenPreferredSizeIsMissing() {
        let editor = NSViewController()
        editor.view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        #expect(MixerNativeEditorHost.measuredSize(editor) == NSSize(width: 800, height: 500))
        editor.preferredContentSize = NSSize(width: CGFloat.nan, height: 0)
        #expect(MixerNativeEditorHost.measuredSize(editor) == NSSize(width: 800, height: 500))
    }

    @Test func landscapeNativeEditorAdoptsPreferredSizeChanges() throws {
        let editor = NSViewController()
        editor.view = NSView(frame: NSRect(x: 0, y: 0, width: 1600, height: 500))
        editor.preferredContentSize = editor.view.frame.size
        let host = MixerNativeEditorHost(editor: editor)
        let window = EpisodeAuxiliaryWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .resizable]
        defer { window.close() }
        host.configure(window, available: NSSize(width: 1000, height: 700))
        let initial = try #require(window.contentView?.frame.size)
        #expect(initial.width == 1000 && abs(initial.height - 312.5) <= 1)
        editor.preferredContentSize = NSSize(width: 600, height: 400)
        host.view.layoutSubtreeIfNeeded()
        #expect(host.editorSize == NSSize(width: 600, height: 400))
        #expect(window.contentAspectRatio == NSSize(width: 600, height: 400))
        let updated = try #require(window.contentView?.frame.size)
        #expect(updated == NSSize(width: 600, height: 400))
    }

    @Test func nativeEditorAdoptsLateFrameRequestsAndPreservesAspectDuringUnconstrainedResize() throws {
        let editor = NSViewController()
        editor.view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        let host = MixerNativeEditorHost(editor: editor)
        let window = EpisodeAuxiliaryWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .resizable]
        defer { window.close() }
        host.configure(window, available: NSSize(width: 1200, height: 900))
        editor.view.setFrameSize(NSSize(width: 740, height: 870))
        #expect(host.editorSize == NSSize(width: 740, height: 870))
        #expect(window.contentAspectRatio == NSSize(width: 740, height: 870))
        window.setContentSize(NSSize(width: 1000, height: 500))
        host.view.needsLayout = true
        host.view.layoutSubtreeIfNeeded()
        let canvas = try #require(host.scrollView.documentView)
        #expect(abs(canvas.frame.width / canvas.frame.height - 740.0 / 870.0) < 0.001)
        #expect(canvas.frame.height <= 500)
        #expect(abs(canvas.bounds.width - 740) < 0.001 && abs(canvas.bounds.height - 870) < 0.001)
    }

    @Test func visibleNativeEditorFollowsWindowResizesWithoutAnExplicitLayoutRequest() async throws {
        let editor = NSViewController()
        editor.view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        editor.preferredContentSize = editor.view.frame.size
        let host = MixerNativeEditorHost(editor: editor)
        let window = EpisodeAuxiliaryWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .resizable]
        defer { window.close() }
        host.configure(window, available: NSSize(width: 1000, height: 700))
        window.makeKeyAndOrderFront(nil)
        for size in [NSSize(width: 400, height: 250), NSSize(width: 960, height: 600),
                     NSSize(width: 640, height: 400)] {
            window.setContentSize(size)
            try await wait("native editor fills \(size)") {
                let viewport = host.view.bounds
                let actual = editor.view.convert(editor.view.bounds, to: host.view)
                return abs(viewport.width - size.width) < 1 && abs(viewport.height - size.height) < 1
                    && abs(actual.minX - viewport.minX) < 1 && abs(actual.minY - viewport.minY) < 1
                    && abs(actual.maxX - viewport.maxX) < 1 && abs(actual.maxY - viewport.maxY) < 1
            }
        }
        let insets = host.scrollView.contentInsets
        #expect(insets.top == 0 && insets.bottom == 0 && insets.left == 0 && insets.right == 0)
        #expect(host.editorSize == NSSize(width: 800, height: 500))
    }

    @Test func nativeStateDictionaryOrderingDoesNotRewriteUnchangedSerializedBytes() throws {
        let state: [String: Any] = ["name": "Synthetic", "opaque": Data([1, 2, 3]), "value": 2.5]
        let xml = try PropertyListSerialization.data(fromPropertyList: state, format: .xml, options: 0)
        let binary = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        #expect(xml != binary)
        #expect(try EpisodeMixerController.sameNativeState(xml, binary, slot: AudioUnitSlotID()))
        let changed = try PropertyListSerialization.data(fromPropertyList: ["opaque": Data([1, 2, 4])],
                                                        format: .binary, options: 0)
        #expect(try !EpisodeMixerController.sameNativeState(xml, changed, slot: AudioUnitSlotID()))
    }

    func ready(durationSeconds: Int = 4) async throws -> AlignmentWaveformRetentionHostedTests.Fixture {
        let f = try await AlignmentWaveformRetentionHostedTests().fixture(cleanupPrimaries: 1, durationSeconds: durationSeconds)
        f.model.placeGroupsAtSourceTime()
        try await wait { !f.model.isWorking && f.document.verifiedModel == f.document.store.residentModel
            && !f.model.isLoadingWaveforms && !f.model.waveformNeedsRefreshAfterSave }
        return f
    }

    func owner(_ f: AlignmentWaveformRetentionHostedTests.Fixture) -> EpisodeWindowController {
        let state = ShowWindowState(store: f.document.store, episodeID: f.model.episodeID)
        state.alignmentModel = f.model
        state.select(.alignment)
        let owner = EpisodeWindowController(state: state)
        f.document.addWindowController(owner)
        if let window = owner.window { owner.state.attach(to: window) }
        return owner
    }

    @Test func consoleUsesExtraViewportHeightForAlignedFaders() async throws {
        let f = try await ready()
        defer { f.close() }
        let owner = owner(f), presentation = owner.state.mixerPresentation
        let host = HostedTimelineWindow(width: 900, height: 650,
            content: MixerView(presentation: presentation).frame(width: 900, height: 650))
        defer { host.close() }
        try await host.settle()
        func faderHeights() -> [CGFloat] {
            host.descendants.compactMap { $0 as? MixerOptionClick.MonitorView }
                .filter { abs($0.frame.width - 70) < 1 && $0.frame.height >= 164 }
                .map(\.frame.height)
        }
        let compact = try #require(faderHeights().first)
        host.view.rootView = MixerView(presentation: presentation).frame(width: 900, height: 1000)
        try await host.settle()
        let expanded = faderHeights()
        #expect(expanded.count >= 2)
        #expect(expanded.allSatisfy { $0 > compact + 200 })
        let first = try #require(expanded.first)
        #expect(expanded.allSatisfy { abs($0 - first) < 1 })
    }

    func wait(_ context: @autoclosure () -> String = "mixer condition", _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(20)
        while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), Comment(rawValue: context()))
    }

    func appleSlot() throws -> AudioUnitSlot {
        let component = try #require(MixerAudioUnits.installedEffects().first {
            $0.identity.manufacturer == 0x6170706C && $0.identity.subtype == 0x6C706173
        })
        return AudioUnitSlot(component: component.identity, productName: component.name)
    }

    func insert(_ slot: AudioUnitSlot, into f: AlignmentWaveformRetentionHostedTests.Fixture) throws {
        let episode = f.model.episodeID
        try #require(f.document.store.apply("Add Apple Test Effect") { model throws(DomainError) in
            try model.settingMasterMix(MasterMixState(inserts: [slot]), in: episode)
        })
    }

    func save(_ document: ShowDocument) async throws {
        let url = try #require(document.presentedFileURL)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            document.save(to: url, ofType: DocumentTypes.show, for: .saveOperation) {
                if let error = $0 { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    @Test(arguments: [Int64(48_000), -96_000])
    func parameterEditorsWorkBeforePlaybackWhenEpisodeDoesNotIncludeZero(firstFrame: Int64) async throws {
        let f = try await ready()
        defer { f.close() }
        let originalBytes = try f.files.map { try Data(contentsOf: $0) }
        let presentation = owner(f).state.mixerPresentation
        let slot = try appleSlot()
        try insert(slot, into: f)
        try #require(f.document.store.apply("Set Episode Boundaries") { model throws(DomainError) in
            try model.settingProductionRange(.init(start: .absolute(frame: firstFrame),
                end: .absolute(frame: firstFrame + 48_000)), in: f.model.episodeID)
        })
        try await save(f.document)
        let before = f.document.store.residentModel
        let hasInitialProcessor = f.model.mixer.processor != nil
        let initiallyPlaying = f.model.canStopAudition
        #expect(!hasInitialProcessor && !initiallyPlaying)
        presentation.openEditor(slot, generic: true)
        try await wait(presentation.error ?? "generic editor before playback") {
            presentation.editorWindow != nil || presentation.error != nil
        }
        try #require(presentation.error == nil, "\(presentation.error ?? "")")
        let parameter = try #require(presentation.parameters.first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 1000
        })
        let preparedFrames = f.model.mixer.processor?.recipe.programFrames
        let changedModelOnOpen = f.document.store.residentModel != before
        let startedPlaybackOnOpen = f.model.canStopAudition
        #expect(preparedFrames == firstFrame..<(firstFrame + 1))
        #expect(!changedModelOnOpen && !startedPlaybackOnOpen)
        presentation.setParameter(parameter, value: 1000)
        try await wait { presentation.parameters.first { $0.address == parameter.address }?.value == 1000 }
        presentation.requestCloseEditor()
        try await wait { presentation.editorWindow == nil }
        try await save(f.document)
        f.model.mixer.invalidatePreparedInstance()
        presentation.openEditor(slot)
        try await wait(presentation.error ?? "native editor before playback") {
            presentation.editorWindow != nil || presentation.error != nil
        }
        try #require(presentation.error == nil, "\(presentation.error ?? "")")
        let restoredValue = presentation.parameters.first { $0.address == parameter.address }?.value
        let startedPlaybackOnReopen = f.model.canStopAudition
        #expect(restoredValue == 1000 && !startedPlaybackOnReopen)
        presentation.requestCloseEditor()
        try await wait { presentation.editorWindow == nil }
        #expect(try f.files.map { try Data(contentsOf: $0) } == originalBytes)
    }

    @Test(arguments: [-6.0, 6.0])
    func recordingInputGainIsAppliedExactlyOnceInMixAndSpeakerListening(gainDB: Double) async throws {
        let f = try await ready()
        defer { f.close() }
        let before = f.document.store.residentModel
        let originalBytes = try f.files.map { try Data(contentsOf: $0) }
        let episode = try #require(before.episode(f.model.episodeID))
        let primary = try #require(episode.speakerAssignments.first?.primary)
        let frames: Range<Int64> = 0..<512
        let raw = try await f.runtime.sourceAuditions(model: before, episode: episode.id,
            sources: [primary.sourceID], outputFrames: frames, applyingInputGain: false)
        let original = try #require(raw[primary.sourceID]?.samples)
        try #require(original.contains { abs($0) > 0.001 })
        try #require(f.document.store.apply("Set Recording Input Gain") { model throws(DomainError) in
            try model.settingInputGain(gainDB, for: primary, in: episode.id)
        })
        try await save(f.document)
        let gained = f.document.store.residentModel
        let multiplier = Float(pow(10, gainDB / 20))
        for timebase in [AlignmentRuntime.AuditionTimebase.acceptedTimeline, .sourceTime] {
            let clips = try await f.runtime.sourceAuditions(model: gained, episode: episode.id,
                sources: [primary.sourceID], outputFrames: frames, applyingCuts: false, timebase: timebase)
            let samples = try #require(clips[primary.sourceID]?.samples)
            let error = zip(samples, original).map { abs($0 - $1 * multiplier) }.max() ?? .infinity
            #expect(samples.count == original.count && error < 0.00001)
        }
        _ = try await f.model.mixer.prepare(programFrames: frames)
        let input = try await f.model.mixer.preparePCM(frames)
        let inputSamples = try #require(input.channels[primary])
        #expect(inputSamples == original, "Production admission must not bake the gain a second time.")
        let output = try await f.model.mixer.renderPrepared(input)
        let left = try #require(output.channels.first)
        let mixError = zip(left, original).map { abs($0 - $1 * multiplier / sqrt(2)) }.max() ?? .infinity
        #expect(left.count == original.count && mixError < 0.00001)
        #expect(try f.files.map { try Data(contentsOf: $0) } == originalBytes)
    }

    @Test func dockDetachReattachUsesOneOriginatingRuntimeAndNoImplicitPlayback() async throws {
        let f = try await ready()
        defer { f.close() }
        let owner = owner(f)
        let state = owner.state, presentation = owner.state.mixerPresentation
        let before = f.document.store.residentModel
        let controller = f.model.mixer
        state.reviewPanelPresented = true
        state.listeningState(for: f.model.episodeID).workspace.reviewPanelHeight = 310
        presentation.showDocked()
        #expect(state.bottomPaneContent == .mixer && state.bottomPanePresented)
        presentation.detach()
        #expect(!state.bottomPanePresented)
        let first = try #require(presentation.detachedWindow?.window)
        #expect(first.styleMask.contains(.resizable) && first.title.contains("Synthetic"))
        #expect(ShowWindowRegistry.state(for: first) === state)
        #expect(first.undoManager === f.document.undoManager)
        presentation.detach()
        presentation.showDocked()
        #expect(!state.bottomPanePresented)
        #expect(presentation.detachedWindow?.window === first)
        #expect(state.alignmentModel === f.model && presentation.controller === controller)
        #expect(!f.model.canStopAudition && f.document.store.residentModel == before)
        state.reviewPanelPresented = true
        #expect(state.bottomPaneContent == .review && presentation.isDetached)
        presentation.reattach()
        #expect(!presentation.isDetached && !first.isVisible)
        #expect(state.bottomPaneContent == .mixer && state.bottomPanePresented)
        #expect(state.listeningState(for: f.model.episodeID).workspace.reviewPanelHeight == 310)
        #expect(f.model.mixer === controller && f.document.store.residentModel == before)
        presentation.detach()
        let last = try #require(presentation.detachedWindow?.window)
        owner.close()
        try await wait { !last.isVisible }
        #expect(presentation.isClosed && !presentation.isDetached)
    }

    @Test func multipleEditorsAndDocumentsDoNotShareMixOrDetachedOwners() async throws {
        let a = try await ready(), b = try await ready()
        defer { a.close(); b.close() }
        let first = owner(a), other = owner(b)
        let firstMix = first.state.mixerPresentation, otherMix = other.state.mixerPresentation
        firstMix.setFader(-12, bus: .master)
        firstMix.detach()
        otherMix.detach()
        #expect(firstMix.controller !== otherMix.controller)
        #expect(firstMix.detachedWindow?.window !== otherMix.detachedWindow?.window)
        #expect(firstMix.mix.master.gainDB == -12 && otherMix.mix.master.gainDB == 0)
        first.close()
        #expect(firstMix.isClosed && !otherMix.isClosed && otherMix.isDetached)
        otherMix.reattach()
    }

    @Test func twoEpisodesInOneDocumentOwnIndependentMixerWindows() async throws {
        let f = try await ready()
        defer { f.close() }
        let second = Episode(title: "Second Synthetic Episode")
        try #require(f.document.store.apply("Add second episode") { model throws(DomainError) in
            try model.addingEpisode(second)
        })
        let a = owner(f)
        let b = EpisodeWindowController(store: f.document.store, episodeID: second.id)
        b.state.alignmentModel = EpisodeAlignmentModel(document: f.document, episodeID: second.id, runtime: f.runtime)
        f.document.addWindowController(b)
        if let window = b.window { b.state.attach(to: window) }
        let first = a.state.mixerPresentation, other = b.state.mixerPresentation
        first.detach()
        other.detach()
        first.setFader(-9, bus: .master)
        #expect(first.mix.master.gainDB == -9 && other.mix.master.gainDB == 0)
        #expect(first.controller !== other.controller)
        #expect(other.detachedWindow?.window?.title.contains(second.title) == true)
        b.close()
        #expect(other.isClosed && !first.isClosed)
        first.reattach()
    }

    @Test func orderedSlotsSupportBypassReorderingRemovalAndUndo() async throws {
        let f = try await ready()
        defer { f.close() }
        let presentation = owner(f).state.mixerPresentation
        let a = try appleSlot(), b = try appleSlot()
        let undo = try #require(f.document.undoManager)
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.groupsByEvent = false
        defer { undo.groupsByEvent = true }
        undo.beginUndoGrouping()
        presentation.changeInserts(.master, action: "Add Two Effects") { $0 + [a, b] }
        try await wait("add: \(presentation.error ?? "")") { presentation.inserts(.master).count == 2 }
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        presentation.changeInserts(.master, action: "Reorder Effects") { Array($0.reversed()) }
        try await wait { presentation.inserts(.master).first?.id == b.id }
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        presentation.changeInserts(.master, action: "Bypass Effect") { slots in
            var slots = slots
            slots[0].bypassed = true
            return slots
        }
        try await wait { presentation.inserts(.master).first?.bypassed == true }
        undo.endUndoGrouping()
        let retained = presentation.inserts(.master)
        undo.beginUndoGrouping()
        presentation.changeInserts(.master, action: "Remove Effect") { $0.filter { $0.id != a.id } }
        try await wait { presentation.inserts(.master).count == 1 && !f.document.mixerTransactions.needsBarrier }
        undo.endUndoGrouping()
        undo.undo()
        #expect(presentation.inserts(.master) == retained)
    }

    @Test func positionedRackEditsRetainNativeStateGapsUndoRedoAndVerifiedSave() async throws {
        let f = try await ready()
        defer { f.close() }
        let owner = owner(f), presentation = owner.state.mixerPresentation
        let earlier = try appleSlot(), later = try appleSlot()
        presentation.changeInserts(.master, action: "Add Later Effect") {
            try MixerInsertRack.adding(later, at: 3, to: $0)
        }
        try await wait { presentation.inserts(.master).first?.rackPosition == 3 }
        #expect(presentation.insertRowCount == 5)
        presentation.changeInserts(.master, action: "Backfill Earlier Effect") {
            try MixerInsertRack.adding(earlier, at: 1, to: $0)
        }
        try await wait { presentation.inserts(.master).count == 2 && !f.document.mixerTransactions.needsBarrier }
        presentation.openEditor(later, generic: true)
        try await wait { presentation.editorWindow != nil || presentation.error != nil }
        try #require(presentation.error == nil, "\(presentation.error ?? "")")
        let processor = try #require(presentation.controller?.processor)
        let parameter = try #require(presentation.parameters.first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 1000
        })
        try await processor.setParameter(slot: later.id, address: parameter.address, value: 1000)
        let undo = try #require(f.document.undoManager)
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.groupsByEvent = false
        defer { undo.groupsByEvent = true }
        undo.beginUndoGrouping()
        presentation.changeInserts(.master, action: "Move Later Effect") {
            try MixerInsertRack.moving(later.id, to: 5, in: $0)
        }
        try await wait { presentation.inserts(.master).last?.rackPosition == 5
            && !f.document.mixerTransactions.needsBarrier }
        undo.endUndoGrouping()
        let moved = presentation.inserts(.master)
        #expect(moved.map(\.rackPosition) == [1, 5])
        #expect(moved.map(\.id) == [earlier.id, later.id])
        #expect(moved.last?.documentState != nil)
        #expect(presentation.insertRowCount == 7)
        undo.undo()
        try await wait { presentation.inserts(.master).map(\.rackPosition) == [1, 3] }
        undo.redo()
        try await wait { presentation.inserts(.master).map(\.rackPosition) == [1, 5] }
        try await save(f.document)
        let saved = try ShowPackageCoder().decode(
            LocalFileOperations().read(#require(f.document.fileURL))).payload
        #expect(saved.episode(f.model.episodeID)?.mix?.master.inserts == presentation.inserts(.master))
        presentation.changeInserts(.master, action: "Remove Earlier Effect") {
            try MixerInsertRack.removing(earlier.id, from: $0)
        }
        try await wait { presentation.inserts(.master).count == 1 }
        let remainingPosition = presentation.inserts(.master).first?.rackPosition
        #expect(remainingPosition == 5 && presentation.insertRowCount == 7)
    }

    @Test func normalPlaySharesTheExistingProductionTransportWhenDetached() async throws {
        let f = try await ready()
        defer { f.close() }
        let presentation = owner(f).state.mixerPresentation
        let before = f.document.store.residentModel, diagnostic = f.model.listening.playback
        presentation.detach()
        #expect(!f.model.canStopAudition)
        f.model.playTransport(interval: 0...2)
        try await wait(f.model.auditionLabel) { f.model.isAuditioning || f.model.lastError != nil }
        try #require(f.model.isAuditioning, "\(f.model.auditionLabel), \(f.model.lastError ?? "")")
        #expect(f.model.hasProductionPlayback)
        try await wait { !f.model.mixer.consoleMeters.levels.isEmpty }
        presentation.setFader(-12, bus: .master)
        presentation.controller?.masterMuted = true
        presentation.reattach()
        #expect(f.model.listening.playback == diagnostic)
        #expect(f.model.isAuditioning)
        f.model.stopAudition()
        #expect(f.document.store.residentModel.episode(f.model.episodeID)?.mix?.master.gainDB == -12)
        #expect(f.document.store.residentModel.episode(f.model.episodeID)?.alignment == before.episode(f.model.episodeID)?.alignment)
    }

    @Test(arguments: [false, true])
    func verifiedProductionPlaysWithoutDecodedWaveformTiles(clearingLoadedTiles: Bool) async throws {
        let f = try await ready()
        let model = clearingLoadedTiles ? f.model : EpisodeAlignmentModel(
            document: f.document, episodeID: f.model.episodeID, runtime: f.runtime,
            listening: EpisodeListeningState())
        defer { model.suspend(); f.close() }
        if clearingLoadedTiles { model.cancelWaveforms() }
        let waveformMap = model.waveformMap
        let needsWaveformRefresh = model.waveformNeedsRefreshAfterSave
        #expect(waveformMap == nil && needsWaveformRefresh)
        let before = f.document.store.residentModel
        let originals = try f.files.map { try Data(contentsOf: $0) }
        model.playProductionMix(interval: 0...1)
        let preparing = model.canStopAudition
        try #require(preparing, "\(model.auditionLabel)")
        try await wait(model.auditionLabel) { model.isAuditioning || model.lastError != nil }
        let started = model.isAuditioning
        try #require(started, "\(model.auditionLabel): \(model.lastError ?? "")")
        try await wait { !model.mixer.consoleMeters.levels.isEmpty }
        try await wait(model.auditionLabel) { !model.canStopAudition }
        let error = model.lastError
        let label = model.auditionLabel
        let end = model.waveformPlayheadSeconds
        let after = f.document.store.residentModel
        let unchangedOriginals = try f.files.map { try Data(contentsOf: $0) } == originals
        #expect(error == nil && label == "Production mix reached the end of the selected program.")
        #expect(end == 1)
        #expect(after == before && unchangedOriginals)
    }

    @Test(arguments: [false, true])
    func productionRejectsPendingTimingEditsAndCanRetryAfterDiscardingThem(groupDraft: Bool) async throws {
        let f = try await ready()
        defer { f.close() }
        let before = f.document.store.residentModel
        if groupDraft { f.model.groupDraftMilliseconds = 10 }
        else { f.model.waveformOffsetMilliseconds += 10 }
        f.model.playProductionMix(interval: 0...1)
        let playing = f.model.canStopAudition
        let error = f.model.lastError
        let state = f.model.mixer.state
        let expected = AlignmentTransportFailure.unverifiedProductionTiming.localizedDescription
        let rejected = f.document.store.residentModel
        #expect(!playing && error == expected && state == .failed(expected))
        #expect(rejected == before)
        f.model.resetWaveformTiming()
        f.model.cancelWaveforms()
        f.model.playProductionMix(interval: 0...1)
        let retryError = f.model.lastError
        #expect(retryError == nil)
        try await wait(f.model.auditionLabel) { f.model.isAuditioning || f.model.lastError != nil }
        let started = f.model.isAuditioning
        try #require(started, "\(f.model.auditionLabel): \(f.model.lastError ?? "")")
        try await wait { !f.model.mixer.consoleMeters.levels.isEmpty }
        try await wait(f.model.auditionLabel) { !f.model.canStopAudition }
        let finalError = f.model.lastError
        let label = f.model.auditionLabel
        let after = f.document.store.residentModel
        #expect(finalError == nil && label == "Production mix reached the end of the selected program.")
        #expect(after == before)
    }

    @Test func productionWithTwoSpeakerInsertsAndAMasterInsertRunsThroughTheProgramEnd() async throws {
        try await runInsertedProduction(drift: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WW_PRODUCTION_TIMING_TESTS"] == "1",
        "Opt-in drift throughput qualification; real-time completion requires optimized WWRender."))
    func driftCorrectedProductionWithInsertsCrossesMultipleSourceWindows() async throws {
        try await runInsertedProduction(drift: true)
    }

    private func runInsertedProduction(drift: Bool) async throws {
        let f = try await AlignmentWaveformRetentionHostedTests().fixture(
            cleanupPrimaries: 2, durationSeconds: drift ? 8 : 4)
        defer { f.close() }
        let originals = try f.files.map { try Data(contentsOf: $0) }
        f.model.placeGroupsAtSourceTime()
        try await wait { !f.model.isWorking && f.document.verifiedModel == f.document.store.residentModel
            && !f.model.isLoadingWaveforms && !f.model.waveformNeedsRefreshAfterSave }
        if drift {
            let target = try #require(f.model.waveformTracks.first { $0.id == f.target })
            f.model.setPositionLocked(false, group: target.group)
            f.model.selectWaveform(target)
            f.model.applyNumeric(ratePPM: 125, offsetMilliseconds: 350)
            try await wait { !f.model.isWorking && f.document.verifiedModel == f.document.store.residentModel
                && !f.model.isLoadingWaveforms && !f.model.waveformNeedsRefreshAfterSave }
            try #require(f.model.lastError == nil, "\(f.model.lastError ?? "")")
        }
        let episode = try #require(f.document.store.residentModel.episode(f.model.episodeID))
        let slots = try (0..<3).map { _ in try appleSlot() }
        try #require(f.document.store.apply("Add Apple Monitoring Inserts") { model throws(DomainError) in
            var result = model
            for (index, assignment) in episode.speakerAssignments.enumerated() {
                result = try result.settingSpeakerMix(
                    SpeakerMixState(speaker: assignment.speakerID, inserts: [slots[index]]), in: episode.id)
            }
            return try result.settingMasterMix(MasterMixState(inserts: [slots[2]]), in: episode.id)
        })
        try await save(f.document)
        let expected = f.document.store.residentModel
        let end = drift ? 6.0 : 1.5
        f.model.playProductionMix(interval: 0...end)
        try await wait(f.model.lastError ?? f.model.auditionLabel) {
            !f.model.canStopAudition || f.model.lastError != nil
        }
        #expect(f.model.lastError == nil, "\(f.model.lastError ?? ""): \(f.model.auditionLabel)")
        #expect(f.model.auditionLabel == "Production mix reached the end of the selected program.")
        #expect(f.model.waveformPlayheadSeconds == end)
        #expect(f.model.mixer.unitStatuses.count == 3)
        #expect(f.document.store.residentModel == expected)
        #expect(try f.files.map { try Data(contentsOf: $0) } == originals)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WW_PRODUCTION_TIMING_TESTS"] == "1",
        "Opt-in source-preparation and controller timing diagnosis on a leased VM."))
    func syntheticDriftPreparationAndControlRoundTripsReportSeparateTimings() async throws {
        let f = try await AlignmentWaveformRetentionHostedTests().fixture(cleanupPrimaries: 2, durationSeconds: 8)
        defer { f.close() }
        f.model.placeGroupsAtSourceTime()
        try await wait { !f.model.isWorking && f.document.verifiedModel == f.document.store.residentModel
            && !f.model.isLoadingWaveforms && !f.model.waveformNeedsRefreshAfterSave }
        let target = try #require(f.model.waveformTracks.first { $0.id == f.target })
        f.model.setPositionLocked(false, group: target.group)
        f.model.selectWaveform(target)
        f.model.applyNumeric(ratePPM: 125, offsetMilliseconds: 350)
        try await wait { !f.model.isWorking && f.document.verifiedModel == f.document.store.residentModel
            && !f.model.isLoadingWaveforms && !f.model.waveformNeedsRefreshAfterSave }
        try #require(f.model.lastError == nil, "\(f.model.lastError ?? "")")
        _ = try await f.model.mixer.prepare(programFrames: 0..<288_000)
        func milliseconds(_ value: Duration) -> Double {
            let parts = value.components
            return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
        }
        for window in 0..<6 {
            let first = Int64(window * 48_000)
            let start = ContinuousClock.now
            let input = try await f.model.mixer.preparePCM(first..<(first + 48_000))
            let prepared = milliseconds(ContinuousClock.now - start)
            var renderTimes: [Double] = []
            var next = first
            while next < input.frames.upperBound {
                let end = min(next + 512, input.frames.upperBound)
                let offset = Int(next - first)
                let channels = input.channels.mapValues { Array($0[offset..<(offset + Int(end - next))]) }
                let renderedAt = ContinuousClock.now
                _ = try await f.model.mixer.renderPrepared(.init(frames: next..<end, channels: channels))
                renderTimes.append(milliseconds(ContinuousClock.now - renderedAt))
                next = end
            }
            print("PRODUCTION_SOURCE_TIMING window=\(window) raw_prepare_ms=\(prepared) "
                + "control_render_mean_ms=\(renderTimes.reduce(0, +) / Double(renderTimes.count)) "
                + "control_render_max_ms=\(renderTimes.max() ?? 0)")
        }
        #expect(f.model.lastError == nil)
    }

    @Test func editorRestartCapturesNativeKnobAndDismissesTheOldInstance() async throws {
        let f = try await ready()
        defer { f.close() }
        let presentation = owner(f).state.mixerPresentation, slot = try appleSlot()
        try insert(slot, into: f)
        presentation.openEditor(slot)
        try await wait("native editor: \(presentation.error ?? "")") {
            presentation.editorWindow != nil || presentation.error != nil
        }
        try #require(presentation.error == nil, "\(presentation.error ?? "")")
        let processor = try #require(f.model.mixer.processor)
        let parameter = try #require(try await processor.parameters(slot: slot.id).first {
            $0.writable && $0.minimum < 1500 && $0.maximum > 1500
        })
        let old = try #require(presentation.editorWindow?.window)
        try await processor.setParameter(slot: slot.id, address: parameter.address, value: 1500)
        _ = try await f.model.mixer.prepare(programFrames: 0..<1)
        presentation.instanceDidChange()
        #expect(!old.isVisible && presentation.editorWindow == nil)
        #expect(f.document.store.residentModel.episode(f.model.episodeID)?.mix?.master.inserts.first?.documentState != nil)
        #expect(abs(try #require(try await f.model.mixer.processor?.parameters(slot: slot.id).first {
            $0.address == parameter.address
        }?.value) - 1500) < 0.1)
    }

    @Test func inputGainUsesSameDocumentValueAndDoesNotFollowPrimaryReplacement() async throws {
        let f = try await ready()
        defer { f.close() }
        let owner = owner(f), episodeID = f.model.episodeID
        let episode = try #require(f.document.store.residentModel.episode(episodeID))
        let assignment = try #require(episode.speakerAssignments.first), primary = try #require(assignment.primary)
        let backup = ChannelReference(sourceID: f.target, statedChannel: 0)
        try #require(f.document.store.apply("Quiet recording gain") { model throws(DomainError) in
            try model.settingInputGain(12, for: primary, in: episodeID)
        })
        owner.state.mixerPresentation.setFader(-6, bus: .speaker(assignment.speakerID))
        owner.state.mixerPresentation.setPan(0.25, speaker: assignment.speakerID)
        try #require(f.document.store.apply("Replace Primary") { model throws(DomainError) in
            try model.usingAsPrimary(backup, for: assignment.speakerID, in: episodeID)
        })
        let mix = owner.state.mixerPresentation.mix
        #expect(mix.inputGainDB(for: primary.sourceID, channel: 0) == 12)
        #expect(mix.inputGainDB(for: f.target, channel: 0) == 0)
        #expect(mix.state(for: assignment.speakerID).gainDB == -6 && mix.state(for: assignment.speakerID).pan == 0.25)
        try await save(f.document)
        let reopened = try ShowPackageCoder().decode(LocalFileOperations().read(#require(f.document.fileURL))).payload
        #expect(reopened.episode(episodeID)?.mix == mix)
        #expect(reopened.episode(episodeID)?.alignment == episode.alignment)
    }

    @Test func genericEditorCapturesDirtyStateUndoRedoSaveAndReload() async throws {
        let f = try await ready()
        defer { f.close() }
        let owner = owner(f), slot = try appleSlot()
        try insert(slot, into: f)
        try await save(f.document)
        let presentation = owner.state.mixerPresentation
        presentation.openEditor(slot, generic: true)
        try await wait("editor: \(presentation.error ?? "no error")") { presentation.editorWindow != nil || presentation.error != nil }
        try #require(presentation.error == nil, "\(presentation.error ?? "")")
        #expect(!f.document.isDocumentEdited, "Opening the editor must not rewrite default/nil document state")
        let parameter = try #require(presentation.parameters.first { $0.writable && $0.minimum < 1000 && $0.maximum > 1000 })
        let undo = try #require(f.document.undoManager)
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.groupsByEvent = false
        undo.removeAllActions()
        undo.beginUndoGrouping()
        presentation.setParameter(parameter, value: 1000)
        try await wait("parameter capture: \(presentation.error ?? "no error"); same controller=\(presentation.controller === f.model.mixer), state=\(String(describing: presentation.controller?.state))") {
            presentation.mix.master.inserts.first?.documentState != nil
        }
        undo.endUndoGrouping()
        #expect(f.document.isDocumentEdited)
        let edited = presentation.mix
        undo.undo()
        try await wait("Undo: \(presentation.error ?? "no error"); \(f.model.mixer.dependencyFailure ?? "no dependency failure"); state bytes=\(presentation.mix.master.inserts.first?.documentState?.count ?? -1), same controller=\(presentation.controller === f.model.mixer), processor=\(f.model.mixer.processor != nil); undo=\(undo.undoMenuItemTitle), redo=\(undo.redoMenuItemTitle)") {
            presentation.mix.master.inserts.first?.documentState == nil && !f.document.mixerTransactions.isBusy
        }
        #expect(presentation.editorWindow == nil && f.model.mixer.processor == nil)
        undo.redo()
        try await wait("Redo: \(presentation.error ?? "no error")") {
            presentation.mix == edited && !f.document.mixerTransactions.isBusy
        }
        try await save(f.document)
        #expect(f.document.verifiedModel == f.document.store.residentModel)
        _ = try await f.model.mixer.prepare(programFrames: 0..<1)
        let recalled = try await f.model.mixer.processor?.parameters(slot: slot.id)
        #expect(abs(try #require(recalled?.first { $0.address == parameter.address }?.value) - 1000) < 0.1)
        undo.groupsByEvent = true
    }

    @MainActor private final class CaptureGate {
        var entered = false
        var release: CheckedContinuation<Void, Never>?
        func pauseOnce() async {
            guard !entered else { return }
            entered = true
            await withCheckedContinuation { release = $0 }
        }
        func resume() { release?.resume(); release = nil }
    }

    @MainActor private final class ObservationTicks {
        private var waiter: CheckedContinuation<Duration, Error>?
        private var canceled = false
        private(set) var requests = 0

        func next() async throws -> Duration {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                if canceled { throw CancellationError() }
                return try await withCheckedThrowingContinuation {
                    waiter = $0
                    requests += 1
                }
            } onCancel: {
                Task { @MainActor in self.cancel() }
            }
        }

        func advance(_ elapsed: Duration = .milliseconds(200)) throws {
            let continuation = try #require(waiter)
            waiter = nil
            continuation.resume(returning: elapsed)
        }

        func cancel() {
            canceled = true
            waiter?.resume(throwing: CancellationError())
            waiter = nil
        }
    }

    private func advance(_ ticks: ObservationTicks, by elapsed: Duration = .milliseconds(200)) async throws {
        let next = ticks.requests + 1
        try ticks.advance(elapsed)
        try await wait("next deterministic editor tick") { ticks.requests == next }
    }

    private func insertPair(into f: AlignmentWaveformRetentionHostedTests.Fixture) throws -> [AudioUnitSlot] {
        let slots = try [appleSlot(), appleSlot()]
        try #require(f.document.store.apply("Add Two Apple Test Effects") { model throws(DomainError) in
            try model.settingMasterMix(.init(inserts: slots), in: f.model.episodeID)
        })
        return slots
    }

    @Test func genericEditsCaptureOnlyEditedSlotAndPreserveOtherSlotBytesThroughUndoRedo() async throws {
        let f = try await ready()
        defer { f.close() }
        let slots = try insertPair(into: f)
        try await save(f.document)
        let controller = f.model.mixer
        _ = try await controller.prepare(programFrames: 0..<1)
        let processor = try #require(controller.processor)
        let parameter = try #require(try await processor.parameters(slot: slots[0].id).first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 1500
        })
        let ticks = ObservationTicks()
        defer { ticks.cancel() }
        controller.waitForEditorObservationTick = { try await ticks.next() }
        controller.observationParameterRevisions = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, 0) })
        var captures: [[AudioUnitSlotID]] = []
        controller.didCaptureNativeStates = { captures.append($0) }
        try await controller.beginEditorObservation(coalescing: "single-slot-editor")
        try await wait { ticks.requests == 1 }
        captures = []
        let undo = try #require(f.document.undoManager)
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.groupsByEvent = false
        defer { undo.groupsByEvent = true }
        undo.removeAllActions()
        undo.beginUndoGrouping()
        try await controller.setParameter(slot: slots[0].id, address: parameter.address,
            value: 1000, coalescing: "single-slot-editor")
        try await controller.setParameter(slot: slots[0].id, address: parameter.address,
            value: 1500, coalescing: "single-slot-editor")
        undo.endUndoGrouping()
        #expect(captures == [[slots[0].id], [slots[0].id]])
        let edited = try #require(f.document.store.residentModel.episode(f.model.episodeID)?.mix)
        #expect(edited.master.inserts[0].documentState != nil)
        #expect(edited.master.inserts[1] == slots[1])
        undo.undo()
        try await wait {
            controller.processor == nil && !f.document.mixerTransactions.isBusy
                && f.document.store.residentModel.episode(f.model.episodeID)?.mix?.master.inserts == slots
        }
        undo.redo()
        try await wait {
            f.document.store.residentModel.episode(f.model.episodeID) != nil
                && !f.model.isWorking && !f.document.mixerTransactions.isBusy
        }
        #expect(f.document.store.residentModel.episode(f.model.episodeID)?.mix == edited)
        _ = try await controller.prepare(programFrames: 0..<1)
        let recalled = try #require(try await controller.processor?.parameters(slot: slots[0].id).first {
            $0.address == parameter.address
        }?.value)
        #expect(abs(recalled - 1500) < 0.1)
    }

    @Test func revisionTicksCaptureChangedSlotsButOpaqueFallbackStillRunsAfterOneSecondAndStop() async throws {
        let f = try await ready()
        defer { f.close() }
        let slots = try insertPair(into: f)
        let controller = f.model.mixer
        _ = try await controller.prepare(programFrames: 0..<1)
        let processor = try #require(controller.processor)
        let parameters = try await processor.parameters(slot: slots[0].id)
        let parameter = try #require(parameters.first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 2000
        })
        let ticks = ObservationTicks()
        defer { ticks.cancel() }
        controller.waitForEditorObservationTick = { try await ticks.next() }
        controller.observationParameterRevisions = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, 0) })
        var captures: [[AudioUnitSlotID]] = []
        controller.didCaptureNativeStates = { captures.append($0) }
        try await controller.beginEditorObservation(coalescing: "bounded-editor")
        try await wait { ticks.requests == 1 }
        #expect(captures == [slots.map(\.id), [slots[0].id], [slots[1].id]])
        captures = []
        let before = f.document.store.residentModel
        // Freeze the revision hint to model a vendor that changes state without notification.
        try await processor.setParameter(slot: slots[0].id, address: parameter.address, value: 1000)
        for _ in 0..<4 { try await advance(ticks) }
        #expect(captures.isEmpty && f.document.store.residentModel == before)
        controller.stop()
        #expect(controller.processor === processor && controller.hasObservedState)
        try await advance(ticks)
        #expect(captures == [[slots[0].id], [slots[1].id]])
        #expect(f.document.store.residentModel.episode(f.model.episodeID)?.mix?.master.inserts[0].documentState != nil)
        #expect(f.document.store.residentModel.episode(f.model.episodeID)?.mix?.master.inserts[1] == slots[1])
        captures = []
        try await processor.setParameter(slot: slots[1].id, address: parameter.address, value: 2000)
        controller.observationParameterRevisions?[slots[1].id] = 1
        try await advance(ticks)
        #expect(captures == [[slots[1].id]])
        try await advance(ticks)
        #expect(captures == [[slots[1].id]], "Unchanged revision ticks must not serialize state.")
        try await controller.endEditorObservation()
        #expect(captures.last == slots.map(\.id), "Editor close must capture the whole chain freshly.")
    }

    @Test func backgroundSweepAllowsRenderingButQueuesGenericEditsAndSaveUntilAtomicPublication() async throws {
        let f = try await ready()
        defer { f.close() }
        let slots = try insertPair(into: f)
        let controller = f.model.mixer
        let recipe = try await controller.prepare(programFrames: 0..<512)
        let processor = try #require(controller.processor)
        let parameter = try #require(try await processor.parameters(slot: slots[0].id).first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 2000
        })
        let ticks = ObservationTicks(), gate = CaptureGate()
        defer { ticks.cancel(); gate.resume() }
        controller.waitForEditorObservationTick = { try await ticks.next() }
        controller.observationParameterRevisions = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, 0) })
        try await controller.beginEditorObservation(coalescing: "interleaved-editor")
        try await wait { ticks.requests == 1 }
        for slot in slots {
            try await processor.setParameter(slot: slot.id, address: parameter.address, value: 1000)
        }
        let before = f.document.store.residentModel
        var captures: [[AudioUnitSlotID]] = []
        controller.didCaptureNativeStates = { captures.append($0) }
        controller.afterObservationSlotCapture = { _ in await gate.pauseOnce() }
        try ticks.advance(.seconds(1))
        try await wait { gate.entered }
        #expect(captures == [[slots[0].id]] && f.document.store.residentModel == before)
        let rendered = try await processor.process(.init(frames: 0..<512,
            channels: Dictionary(uniqueKeysWithValues: recipe.routes.map {
                ($0.reference, [Float](repeating: 0.25, count: 512))
            })))
        #expect(rendered.frameCount == max(0, 512 - processor.latencyFrames),
            "Rendering must complete while the sweep is between vendor getters.")
        let editing = Task {
            try await controller.setParameter(slot: slots[0].id, address: parameter.address,
                value: 2000, coalescing: "interleaved-editor")
        }
        try await wait { controller.pendingStateOperations == 2 }
        let saving = Task { try await save(f.document) }
        try await wait { f.document.mixerTransactions.isBusy }
        #expect(f.document.store.residentModel == before, "No partial background state may escape to the document.")
        gate.resume()
        try await editing.value
        try await saving.value
        #expect(f.document.verifiedModel == f.document.store.residentModel)
        #expect(captures.prefix(2) == [[slots[0].id], [slots[1].id]])
        #expect(captures.contains(slots.map(\.id)), "Save must perform a fresh whole-chain capture.")
        try await controller.endEditorObservation()
        _ = try await controller.prepare(programFrames: 0..<1)
        let recalled = try #require(controller.processor)
        let first = try #require(try await recalled.parameters(slot: slots[0].id).first {
            $0.address == parameter.address
        }?.value)
        let second = try #require(try await recalled.parameters(slot: slots[1].id).first {
            $0.address == parameter.address
        }?.value)
        #expect(abs(first - 2000) < 0.1 && abs(second - 1000) < 0.1)
    }

    @Test func notifiedEditDuringSweepRejectsMixedCandidateAndFreshCaptureRecoversBothSlots() async throws {
        let f = try await ready()
        defer { f.close() }
        let slots = try insertPair(into: f)
        let controller = f.model.mixer
        _ = try await controller.prepare(programFrames: 0..<1)
        let processor = try #require(controller.processor)
        let parameter = try #require(try await processor.parameters(slot: slots[0].id).first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 2000
        })
        let ticks = ObservationTicks(), gate = CaptureGate()
        defer { ticks.cancel(); gate.resume() }
        controller.waitForEditorObservationTick = { try await ticks.next() }
        controller.observationParameterRevisions = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, 0) })
        try await controller.beginEditorObservation(coalescing: "revision-race")
        try await wait { ticks.requests == 1 }
        for slot in slots {
            try await processor.setParameter(slot: slot.id, address: parameter.address, value: 1000)
        }
        let before = f.document.store.residentModel
        controller.afterObservationSlotCapture = { _ in await gate.pauseOnce() }
        try ticks.advance(.seconds(1))
        try await wait { gate.entered }
        try await processor.setParameter(slot: slots[0].id, address: parameter.address, value: 2000)
        controller.observationParameterRevisions?[slots[0].id] = 1
        gate.resume()
        try await wait { ticks.requests == 2 }
        #expect(f.document.store.residentModel == before, "An old A/new B sweep must not publish after A's revision changes.")
        try await controller.captureAndPersist(coalescing: "revision-race")
        #expect(f.document.store.residentModel.episode(f.model.episodeID)?.mix?.master.inserts.allSatisfy {
            $0.documentState != nil
        } == true)
        try await controller.endEditorObservation()
    }

    @Test func failedBackgroundSweepPublishesNothingAndFreshBarrierCanRecover() async throws {
        let f = try await ready()
        defer { f.close() }
        let slots = try insertPair(into: f)
        let controller = f.model.mixer
        _ = try await controller.prepare(programFrames: 0..<1)
        let processor = try #require(controller.processor)
        let parameter = try #require(try await processor.parameters(slot: slots[0].id).first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 1000
        })
        let ticks = ObservationTicks()
        defer { ticks.cancel() }
        controller.waitForEditorObservationTick = { try await ticks.next() }
        controller.observationParameterRevisions = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, 0) })
        try await controller.beginEditorObservation(coalescing: "failed-sweep")
        try await wait { ticks.requests == 1 }
        for slot in slots {
            try await processor.setParameter(slot: slot.id, address: parameter.address, value: 1000)
        }
        let before = f.document.store.residentModel
        let failure = MixerFailure.state(slots[1].id, "synthetic second-slot observation failure")
        controller.afterObservationSlotCapture = { id in
            if id == slots[1].id { throw failure }
        }
        try ticks.advance(.seconds(1))
        try await wait { controller.state == .failed(failure.localizedDescription) }
        #expect(f.document.store.residentModel == before && controller.hasObservedState)
        controller.afterObservationSlotCapture = nil
        try await controller.captureAndPersist(coalescing: "failed-sweep")
        #expect(f.document.store.residentModel.episode(f.model.episodeID)?.mix?.master.inserts.allSatisfy {
            $0.documentState != nil
        } == true)
        try await controller.endEditorObservation()
    }

    @Test func closeCancelsPartialSweepThenCapturesFreshStateBeforeRetiringProcessor() async throws {
        let f = try await ready()
        defer { f.close() }
        let slots = try insertPair(into: f)
        let controller = f.model.mixer
        _ = try await controller.prepare(programFrames: 0..<1)
        let processor = try #require(controller.processor)
        let parameter = try #require(try await processor.parameters(slot: slots[0].id).first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 2000
        })
        let ticks = ObservationTicks(), gate = CaptureGate()
        defer { ticks.cancel(); gate.resume() }
        controller.waitForEditorObservationTick = { try await ticks.next() }
        controller.observationParameterRevisions = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, 0) })
        try await controller.beginEditorObservation(coalescing: "retiring-editor")
        try await wait { ticks.requests == 1 }
        let before = f.document.store.residentModel
        var captures: [[AudioUnitSlotID]] = []
        controller.didCaptureNativeStates = { captures.append($0) }
        controller.afterObservationSlotCapture = { _ in await gate.pauseOnce() }
        try ticks.advance(.seconds(1))
        try await wait { gate.entered }
        let closing = Task { try await controller.endEditorObservation() }
        try await wait { controller.editorObservationKey == nil }
        for slot in slots {
            try await processor.setParameter(slot: slot.id, address: parameter.address, value: 2000)
        }
        #expect(f.document.store.residentModel == before)
        gate.resume()
        try await closing.value
        #expect(captures == [[slots[0].id], slots.map(\.id)],
            "The canceled sweep must neither read its second slot nor publish; close captures both anew.")
        controller.invalidatePreparedInstance()
        let retired = f.document.store.residentModel
        for _ in 0..<5 { await Task.yield() }
        #expect(controller.processor == nil && f.document.store.residentModel == retired)
        #expect(captures == [[slots[0].id], slots.map(\.id)])
        _ = try await controller.prepare(programFrames: 0..<1)
        let reloaded = try #require(controller.processor)
        for slot in slots {
            let value = try #require(try await reloaded.parameters(slot: slot.id).first {
                $0.address == parameter.address
            }?.value)
            #expect(abs(value - 2000) < 0.1)
        }
    }

    @Test func suspendedObservationQueuedBehindCaptureNeverReadsRetiredProcessor() async throws {
        let f = try await ready()
        defer { f.close() }
        let slots = try insertPair(into: f)
        let controller = f.model.mixer
        _ = try await controller.prepare(programFrames: 0..<1)
        let ticks = ObservationTicks(), gate = CaptureGate()
        defer { ticks.cancel(); gate.resume() }
        controller.waitForEditorObservationTick = { try await ticks.next() }
        controller.observationParameterRevisions = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, 0) })
        try await controller.beginEditorObservation(coalescing: "queued-editor")
        try await wait { ticks.requests == 1 }
        var captures: [[AudioUnitSlotID]] = []
        controller.didCaptureNativeStates = { captures.append($0) }
        controller.beforeStateCapture = { await gate.pauseOnce() }
        let capturing = Task { try await controller.captureAndPersist(coalescing: "queued-editor") }
        try await wait { gate.entered }
        try ticks.advance(.seconds(1))
        try await wait { controller.pendingStateOperations == 2 }
        let suspending = Task { await controller.suspendEditorObservation() }
        try await wait { controller.editorObservationKey == nil }
        gate.resume()
        try await capturing.value
        await suspending.value
        controller.invalidatePreparedInstance()
        #expect(captures == [slots.map(\.id)], "An obsolete queued observation must stop before any getter.")
        #expect(controller.processor == nil)
    }

    @Test func overlappingPollAndCloseDrainBeforeFinalCaptureWithoutStalePublication() async throws {
        let f = try await ready()
        defer { f.close() }
        let slot = try appleSlot()
        try insert(slot, into: f)
        let controller = f.model.mixer
        _ = try await controller.prepare(programFrames: 0..<1)
        let processor = try #require(controller.processor)
        let parameter = try #require(try await processor.parameters(slot: slot.id).first {
            $0.writable && $0.minimum < 2000 && $0.maximum > 2000
        })
        let gate = CaptureGate()
        defer { gate.resume() }
        controller.beforeStateCapture = { await gate.pauseOnce() }
        try await controller.beginEditorObservation(coalescing: "overlapping-native-editor")
        try await wait { gate.entered }
        try await processor.setParameter(slot: slot.id, address: parameter.address, value: 1000)
        let closing = Task { try await controller.endEditorObservation() }
        await Task.yield()
        try await processor.setParameter(slot: slot.id, address: parameter.address, value: 2000)
        gate.resume()
        try await closing.value
        #expect(controller.editorObservationKey == nil)
        #expect(!controller.hasObservedState)
        #expect(controller.state == .ready)
        let captured = try #require(f.document.store.residentModel.episode(f.model.episodeID)?.mix?.master.inserts.first?.documentState)
        #expect(!captured.isEmpty)
        _ = try await controller.prepare(programFrames: 0..<1)
        #expect(abs(try #require(try await controller.processor?.parameters(slot: slot.id).first {
            $0.address == parameter.address
        }?.value) - 2000) < 0.1)
    }

    @Test(arguments: [false, true])
    func saveCapturesUnpolledNativeStateWithoutSuspendingObservation(automatic: Bool) async throws {
        let preference = PersistenceEnvironment.autosaveGate.preference
        if automatic {
            PersistenceEnvironment.autosaveGate.preference = AutosavePreference(enabled: true, delaySeconds: 30)
        }
        defer { PersistenceEnvironment.autosaveGate.preference = preference }
        let f = try await ready()
        defer { f.close() }
        let undo = try #require(f.document.undoManager)
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.groupsByEvent = false
        defer { undo.groupsByEvent = true }
        let slot = try appleSlot()
        try insert(slot, into: f)
        let controller = f.model.mixer
        _ = try await controller.prepare(programFrames: 0..<1)
        let processor = try #require(controller.processor)
        let parameter = try #require(try await processor.parameters(slot: slot.id).first {
            $0.writable && $0.minimum < 2000 && $0.maximum > 2000
        })
        let gate = CaptureGate()
        defer { gate.resume() }
        controller.beforeStateCapture = { await gate.pauseOnce() }
        try await controller.beginEditorObservation(coalescing: "native-save")
        try await wait { gate.entered }
        let saving = Task {
            if automatic {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    f.document.autosave(withImplicitCancellability: false) { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
            } else {
                try await save(f.document)
            }
        }
        try await wait { f.document.mixerTransactions.isBusy }
        #expect(controller.editorObservationKey == "native-save")
        try await processor.setParameter(slot: slot.id, address: parameter.address, value: 2000)
        gate.resume()
        try await saving.value
        let verifiedMatchesCurrent = f.document.verifiedModel == f.document.store.residentModel
        let editedAfterSave = f.document.isDocumentEdited
        #expect(verifiedMatchesCurrent && !editedAfterSave)
        #expect(controller.editorObservationKey == "native-save")
        try await controller.endEditorObservation()
        _ = try await controller.prepare(programFrames: 0..<1)
        #expect(abs(try #require(try await controller.processor?.parameters(slot: slot.id).first {
            $0.address == parameter.address
        }?.value) - 2000) < 0.1)
    }

    @Test(arguments: [false, true])
    func slowSaveKeepsEditorAndRenderingLiveAndLeavesLaterEditsDirty(beforeEncoding: Bool) async throws {
        let f = try await ready(durationSeconds: 20)
        defer { f.close() }
        let preference = PersistenceEnvironment.autosaveGate.preference
        PersistenceEnvironment.autosaveGate.preference = AutosavePreference(enabled: true, delaySeconds: 30)
        defer { PersistenceEnvironment.autosaveGate.preference = preference }
        let presentation = owner(f).state.mixerPresentation
        let slot = try appleSlot()
        try insert(slot, into: f)
        try await save(f.document)
        f.model.playProductionMix(interval: 0...20)
        try await wait(f.model.auditionLabel) { f.model.isAuditioning || f.model.lastError != nil }
        try #require(f.model.isAuditioning)
        presentation.openEditor(slot, generic: true)
        try await wait { presentation.editorWindow != nil || presentation.error != nil }
        try #require(presentation.error == nil)
        let editor = try #require(presentation.editorWindow?.window)
        let controller = f.model.mixer
        let processor = try #require(controller.processor)
        let parameter = try #require(presentation.parameters.first {
            $0.writable && $0.minimum < 1000 && $0.maximum > 1000
        })
        let undo = try #require(f.document.undoManager)
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.groupsByEvent = false
        defer { undo.groupsByEvent = true }
        try #require(f.document.store.apply("Rename before save") { model throws(DomainError) in
            try model.renamingShow(to: "Snapshot before save")
        })
        try await wait { f.document.isDocumentEdited }
        let gate = SaveWorkerGate()
        let previousHooks = ShowDocument.debugPublicationHooks
        if beforeEncoding {
            ShowDocument.debugBeforeSaveEncoding = { gate.pauseOnce() }
        } else {
            ShowDocument.debugPublicationHooks = gate
        }
        defer {
            gate.resume()
            ShowDocument.debugBeforeSaveEncoding = nil
            ShowDocument.debugPublicationHooks = previousHooks
        }
        let priorURL = try #require(f.document.fileURL)
        let priorBytes = try LocalFileOperations().read(priorURL)
        let saving = Task { try await save(f.document) }
        try await wait { gate.entered }
        let savedSnapshot = f.document.store.residentModel
        let url = try #require(f.document.presentedFileURL)
        let statusWhileSaving = f.document.saveStatus.state
        #expect(!gate.ranOnMainThread && !gate.timedOut)
        #expect(!statusWhileSaving.isCoherentlySaved)
        #expect(try LocalFileOperations().read(url) == priorBytes)
        let editorVisible = editor.isVisible
        let observing = controller.editorObservationKey != nil
        let busy = f.document.mixerTransactions.isBusy
        let canEdit = presentation.canEdit
        #expect(editorVisible && observing && !busy && canEdit)
        let playhead = f.model.waveformPlayheadSeconds
        presentation.setParameter(parameter, value: 1000)
        try await wait("live parameter: \(presentation.error ?? "")") {
            f.document.store.residentModel != savedSnapshot && !f.document.mixerTransactions.isBusy
        }
        let editingError = presentation.error
        let stillVisible = editor.isVisible
        let sameProcessor = controller.processor === processor
        #expect(editingError == nil && stillVisible && sameProcessor)
        let liveValue = try #require(try await processor.parameters(slot: slot.id).first {
            $0.address == parameter.address
        }?.value)
        #expect(abs(liveValue - 1000) < 0.1)
        try await wait { f.model.waveformPlayheadSeconds > playhead + 0.05 || f.model.lastError != nil }
        let stillPlaying = f.model.isAuditioning
        let playbackError = f.model.lastError
        #expect(stillPlaying && playbackError == nil)
        let automaticError = await withCheckedContinuation { continuation in
            f.document.autosave(withImplicitCancellability: true) {
                continuation.resume(returning: $0)
            }
        }
        #expect((automaticError as? CocoaError)?.code == .userCancelled)
        #expect(!gate.timedOut, "Editing and rendering must proceed before the persistence worker is released.")
        gate.resume()
        try await saving.value
        try await f.document.ensureVerifiedEpisodeLoaded(f.model.episodeID)
        let verified = f.document.verifiedModel
        let edited = f.document.store.residentModel
        let isEdited = f.document.isDocumentEdited
        let isSaved = f.document.status.saveStatus.state.isVerifiedOnDisk
        #expect(verified == savedSnapshot && edited != savedSnapshot)
        #expect(isEdited && !isSaved)
        let savedMatches = try ShowPackageCoder().decode(LocalFileOperations().read(url)).payload == savedSnapshot
        #expect(savedMatches)
        ShowDocument.debugBeforeSaveEncoding = nil
        ShowDocument.debugPublicationHooks = previousHooks
        try await save(f.document)
        try await f.document.ensureVerifiedEpisodeLoaded(f.model.episodeID)
        let savedEdit = f.document.verifiedModel
        let editedAfterSave = f.document.isDocumentEdited
        #expect(savedEdit == edited && !editedAfterSave)
        f.model.stopAudition()
        try await controller.endEditorObservation()
        _ = try await controller.prepare(programFrames: 0..<1)
        let recalled = try #require(try await controller.processor?.parameters(slot: slot.id).first {
            $0.address == parameter.address
        }?.value)
        #expect(abs(recalled - 1000) < 0.1)
    }

    @Test func overlappingSavesSerializeTheirCandidatesWithoutLockingDocumentEdits() async throws {
        let f = try await ready()
        defer { f.close() }
        let gate = CaptureGate()
        var completions = 0
        ShowDocument.debugBeforeSaveCompletion = {
            completions += 1
            await gate.pauseOnce()
        }
        defer {
            gate.resume()
            ShowDocument.debugBeforeSaveCompletion = nil
        }
        let first = Task { try await save(f.document) }
        try await wait { gate.entered }
        try #require(f.document.store.apply("Change Master Gain During Save") { model throws(DomainError) in
            var master = model.episode(f.model.episodeID)?.mix?.master ?? MasterMixState()
            master.gainDB = -6
            return try model.settingMasterMix(master, in: f.model.episodeID)
        })
        let edited = f.document.store.residentModel
        let second = Task { try await save(f.document) }
        for _ in 0..<10 { await Task.yield() }
        let busy = f.document.mixerTransactions.isBusy
        #expect(completions == 1 && !busy)
        gate.resume()
        try await first.value
        try await second.value
        let verified = f.document.verifiedModel
        let isEdited = f.document.isDocumentEdited
        let isSaved = f.document.status.saveStatus.state.isVerifiedOnDisk
        #expect(completions == 2 && verified == edited)
        #expect(!isEdited && isSaved)
    }

    @Test func undoBarrierDrainsPollAndNoLateCaptureCanOverwriteUndoOrRedo() async throws {
        let f = try await ready()
        defer { f.close() }
        let owner = owner(f), slot = try appleSlot()
        try insert(slot, into: f)
        try await save(f.document)
        let controller = f.model.mixer
        _ = try await controller.prepare(programFrames: 0..<1)
        let processor = try #require(controller.processor)
        let parameter = try #require(try await processor.parameters(slot: slot.id).first {
            $0.writable && $0.minimum < 2000 && $0.maximum > 2000
        })
        let undo = try #require(f.document.undoManager)
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.groupsByEvent = false
        undo.removeAllActions()
        defer { undo.groupsByEvent = true }
        let gate = CaptureGate()
        defer { gate.resume() }
        controller.beforeStateCapture = { await gate.pauseOnce() }
        try await controller.beginEditorObservation(coalescing: "native-undo-overlap")
        try await wait { gate.entered }
        try await processor.setParameter(slot: slot.id, address: parameter.address, value: 1000)
        undo.undo()
        try await wait { controller.editorObservationKey == nil }
        try await processor.setParameter(slot: slot.id, address: parameter.address, value: 2000)
        gate.resume()
        try await wait("overlap Undo: \(owner.state.mixerPresentation.error ?? "")") {
            controller.processor == nil && !f.document.mixerTransactions.isBusy
                && f.document.store.residentModel.episode(f.model.episodeID) != nil && !f.model.isWorking
        }
        #expect(owner.state.mixerPresentation.mix.master.inserts.first?.documentState == nil)
        let restored = f.document.store.residentModel
        for _ in 0..<10 { await Task.yield() }
        #expect(f.document.store.residentModel == restored && !controller.hasObservedState)
        undo.redo()
        try await wait {
            f.document.store.residentModel.episode(f.model.episodeID) != nil
                && !f.model.isWorking && !f.document.mixerTransactions.isBusy
        }
        #expect(owner.state.mixerPresentation.mix.master.inserts.first?.documentState != nil)
        controller.beforeStateCapture = nil
        _ = try await controller.prepare(programFrames: 0..<1)
        #expect(abs(try #require(try await controller.processor?.parameters(slot: slot.id).first {
            $0.address == parameter.address
        }?.value) - 2000) < 0.1)
    }

    @Test func originCloseCapturesEditorAndEpisodeDeletionCanUndoWithoutOrphanWindows() async throws {
        let f = try await ready()
        defer { f.close() }
        f.document.retainForLibrary(in: nil)
        let owner = owner(f), presentation = owner.state.mixerPresentation, slot = try appleSlot()
        try insert(slot, into: f)
        presentation.detach()
        presentation.openEditor(slot, generic: true)
        try await wait("close editor: \(presentation.error ?? "")") {
            presentation.editorWindow != nil || presentation.error != nil
        }
        try #require(presentation.error == nil)
        let processor = try #require(f.model.mixer.processor)
        let parameter = try #require(try await processor.parameters(slot: slot.id).first {
            $0.writable && $0.minimum < 1500 && $0.maximum > 1500
        })
        try await processor.setParameter(slot: slot.id, address: parameter.address, value: 1500)
        owner.close()
        try await wait("origin close: \(presentation.error ?? "")") { presentation.isClosed }
        #expect(presentation.editorWindow == nil && !presentation.isDetached && f.model.mixer.processor == nil)
        #expect(f.document.store.residentModel.episode(f.model.episodeID)?.mix?.master.inserts.first?.documentState != nil)

        let reopened = try #require(f.document.openEpisode(f.model.episodeID))
        try await wait { reopened.state.alignmentModel != nil }
        let mixer = reopened.state.mixerPresentation
        mixer.detach()
        #expect(mixer.isDetached && !mixer.isClosed)
        let undo = try #require(f.document.undoManager)
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.groupsByEvent = false
        defer { undo.groupsByEvent = true }
        undo.beginUndoGrouping()
        try #require(f.document.store.apply("Delete Synthetic Episode") { model throws(DomainError) in
            try model.removingEpisode(f.model.episodeID)
        })
        undo.endUndoGrouping()
        #expect(!mixer.isDetached && !mixer.isClosed && !mixer.canEdit)
        undo.undo()
        #expect(mixer.canEdit && !mixer.isClosed)
        mixer.detach()
        #expect(mixer.isDetached)
        mixer.reattach()
    }

    @Test func missingUnitRetainsOpaqueStateAndReadOnlyRefusesEdits() async throws {
        let f = try await ready()
        defer { f.close() }
        let owner = owner(f)
        let state = try PropertyListSerialization.data(fromPropertyList: ["vendor": "retained"], format: .binary, options: 0)
        let slot = AudioUnitSlot(component: .init(type: 0x61756678, subtype: 0x77777473, manufacturer: 0x77777473),
            productName: "Synthetic Missing Unit", documentState: state)
        try insert(slot, into: f)
        do {
            _ = try await f.model.mixer.prepare(programFrames: 0..<1)
            Issue.record("Missing unit must not silently bypass")
        } catch MixerFailure.missingUnit(let id) { #expect(id == slot.id) }
        #expect(owner.state.mixerPresentation.mix.master.inserts == [slot])
        f.document.status.setFormatUpdate(.needed)
        let prior = f.document.store.residentModel
        owner.state.mixerPresentation.setFader(-20, bus: .master)
        #expect(f.document.store.residentModel == prior && !owner.state.mixerPresentation.canEdit)
        f.document.status.setFormatUpdate(nil)
    }
}
