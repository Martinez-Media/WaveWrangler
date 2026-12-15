import Foundation
import Testing
import WWCore

@Suite("Episode cleanup range and transcript state")
struct EpisodeCleanupTests {
    @Test func loosePhraseScanPreservesOriginalTokensAndTiming() throws {
        var sample = transcript()
        sample.words = Array(sample.words.prefix(2))
        sample.words[0].text = "you"
        sample.words[1].text = "know,"
        let words = try FillerWords(text: "er, erm, uh, um, you know")
        let vocabulary = [sample.speaker: words]
        let exact = EpisodeCleanup(transcripts: [sample]).proposingFillers(words: vocabulary, refreshingPending: true)
        #expect(exact.fillerReviews?.map(\.detectedText) == ["you know,"])
        sample.words.insert(TranscriptWord(text: "—"), at: 1)
        sample.words[0].text = "“YOU\u{a0}"
        let scan = EpisodeCleanup(transcripts: [sample]).proposingFillers(words: vocabulary, refreshingPending: true)
        let review = try #require(scan.fillerReviews?.first)
        #expect(review.phraseWords == sample.words)
        #expect(review.bounds.alignedStart == 1 && review.bounds.alignedEnd == 1.75)
        #expect(review.isValid && review.matches(sample))
        #expect(scan.proposingFillers(words: vocabulary, refreshingPending: true) == scan)
        sample.words[1].text = "really"
        #expect(!review.matches(sample))
        #expect(FillerTimingReview.detections(in: sample, words: words).isEmpty)
        sample.words = Array(sample.words.prefix(1))
        sample.words[0].text = "You,…\t★\u{200b}KNOW!"
        let embedded = try #require(FillerTimingReview.detections(in: sample, words: words).first)
        #expect(embedded.isValid && embedded.detectedText == sample.words[0].text)
    }

    @Test func fillerPhrasesPreferLongestTimedMatchAndRefuseGaps() throws {
        func word(_ text: String, _ start: Int64) -> TranscriptWord {
            .init(text: text, sourceStartFrame: start, sourceEndFrame: start + 4_800,
                  alignedStart: Double(start) / 48_000, alignedEnd: Double(start + 4_800) / 48_000)
        }
        let tokens = [word("You,", 0), word("KNOW", 4_800), word("what", 9_600), word("um", 14_400),
                      word("you", 19_200), word("know", 60_000), word("you know", 70_000)]
        var transcript = SpeakerTranscript(speaker: SpeakerID(), primary: .init(sourceID: SourceID(), statedChannel: 0),
            sourceRate: 48_000, sourceIdentity: String(repeating: "a", count: 64), alignmentRevision: 1,
            model: "fixture", workingRange: nil, words: tokens)
        let words = try FillerWords(["you know", "you know what", "um"])
        let reviews = FillerTimingReview.detections(in: transcript, words: words)
        #expect(reviews.map(\.detectedText) == ["You, KNOW what", "um", "you know"])
        let first = try #require(reviews.first)
        #expect(first.bounds.sourceEndFrame == 14_400)
        let valid = reviews.allSatisfy(\.isValid)
        #expect(valid)
        #expect(first.matches(transcript))
        let decoded = try JSONDecoder().decode(FillerTimingReview.self, from: JSONEncoder().encode(first))
        #expect(decoded == first)
        transcript.words.swapAt(1, 2)
        #expect(!first.matches(transcript))
        #expect(!FillerWords.defaults.hasPhrases)
    }

    @Test func configuredWordsNormalizeMatchWholeWordsAndInheritBySpeaker() throws {
        let words = try FillerWords(text: " Like, UM\nlike, (Éh)")
        #expect(words.words == ["like", "um", "éh"])
        #expect(words.contains("“LIKE!”"))
        #expect(!words.contains("likely") && !words.contains("um-hum"))
        let phrase = try FillerWords(text: " You   KNOW ")
        #expect(phrase.words == ["you know"])
        #expect(try FillerWords(text: "you—know") == phrase)
        for invalid in ["uh2", "---", String(repeating: "a", count: 65)] {
            #expect(throws: DomainError.invalidFillerWords) { try FillerWords(text: invalid) }
        }
        let speaker = Speaker(name: "Host")
        var model = ShowDocumentModel(show: Show(title: "Show"), speakers: [speaker])
        #expect(model.fillerWords(for: speaker.id, appDefaults: words) == words)
        let showWords = try FillerWords(["well"])
        model = try model.settingFillerWords(showWords)
        #expect(model.fillerWords(for: speaker.id, appDefaults: words) == showWords)
        let disabled = try FillerWords([])
        model = try model.settingFillerWords(disabled, for: speaker.id)
        #expect(model.fillerWords(for: speaker.id, appDefaults: words).words.isEmpty)
        model = try model.settingFillerWords(nil, for: speaker.id)
        #expect(model.fillerWords(for: speaker.id, appDefaults: words) == showWords)
        #expect(model.validationIssues().isEmpty)
    }

    @Test func configuredRescanPreservesJudgmentsCutsAndCapturedVocabulary() throws {
        let transcript = transcript()
        var cleanup = EpisodeCleanup(transcripts: [transcript]).proposingFillers()
        cleanup.fillerReviews![0].decision = .rejected
        let retained = cleanup.fillerReviews![0]
        let cutLinked = cleanup.fillerReviews![1]
        cleanup.manualCuts = [.init(markerID: cutLinked.id, alignmentRevision: 1, startFrame: 72_000, endFrame: 84_000)]
        let words = try FillerWords(["summer"])
        let refreshed = cleanup.proposingFillers(words: [transcript.speaker: words], refreshingPending: true)
        let reviews = try #require(refreshed.fillerReviews)
        #expect(reviews.count == 3)
        #expect(reviews[0] == retained && reviews[1] == cutLinked)
        #expect(reviews[2].word?.text == "summer")
        #expect(reviews[2].detectorWords == words && reviews[2].isValid)
        #expect(refreshed.transcripts == cleanup.transcripts && refreshed.manualCuts == cleanup.manualCuts)
        #expect(refreshed.proposingFillers(words: [transcript.speaker: words], refreshingPending: true) == refreshed)
        let disabled = refreshed.proposingFillers(words: [transcript.speaker: try FillerWords([])], refreshingPending: true)
        #expect(disabled.fillerReviews == [retained, cutLinked])
        #expect(disabled.isValid)
    }

    @Test func configuredDetectorRejectsForgedRulesAndRetainsLegacyProvenance() throws {
        let transcript = transcript()
        let legacy = FillerTimingReview(origin: .detected, speaker: transcript.speaker, primary: transcript.primary,
            sourceRate: transcript.sourceRate, sourceIdentity: transcript.sourceIdentity, alignmentRevision: 1,
            transcriptID: transcript.id, word: transcript.words[0], modelRecipe: transcript.model,
            detectorRecipe: "exact-hesitations/1:um,uh,erm,er",
            initialBounds: FillerTimingBounds(word: transcript.words[0])!,
            detectedBounds: FillerTimingBounds(word: transcript.words[0])!)
        #expect(legacy.isValid)
        let encoded = try JSONEncoder().encode(FillerTimingReview.detections(in: transcript)[0])
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["detectorWords"] = ["words": ["summer"]]
        let forged = try JSONDecoder().decode(FillerTimingReview.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!forged.isValid)
        #expect(try JSONDecoder().decode(FillerTimingReview.self, from: JSONEncoder().encode(legacy)) == legacy)
    }

    @Test func speakerMutesAreChannelSpecificAndInvalidateProcessingNotMedia() throws {
        let source = SourceID(), backup = SourceID(), speaker = SpeakerID(), other = SpeakerID()
        let mute = SpeakerMuteRegion(speaker: speaker, alignmentRevision: 1, startFrame: 48_000, endFrame: 96_000)
        var episode = Episode(title: "Synthetic", speakerAssignments: [
            .init(speakerID: speaker, primary: .init(sourceID: source, statedChannel: 0),
                  backups: [.init(sourceID: backup, statedChannel: 0)]),
            .init(speakerID: other, primary: .init(sourceID: source, statedChannel: 1)),
        ], alignment: .init(acceptedRevision: 1))
        let original = episode
        episode.cleanup = .init(speakerMuteRegions: [mute])
        #expect(episode.speakerMuteRegions(for: source, channel: 0, channelCount: 2) == [mute])
        #expect(episode.speakerMuteRegions(for: source, channel: 1, channelCount: 2).isEmpty)
        #expect(episode.speakerMuteRegions(for: backup, channel: 0, channelCount: 1) == [mute])
        #expect(EpisodeMediaInputs(episode) == EpisodeMediaInputs(original))
        #expect(!EpisodeProcessingInputs(episode).hasSameProgramInputs(as: EpisodeProcessingInputs(original)))
        #expect(try episode.manualCutTimeline().removals.isEmpty)
        episode.alignment?.acceptedRevision = 2
        #expect(episode.activeSpeakerMuteRegions.isEmpty)
        #expect(episode.cleanup?.speakerMuteRegions == [mute], "Stale edits remain recoverable, not rebound to new timing")
        episode.cleanup = try episode.cleanup?.resettingForReplacementAlignment()
        #expect(episode.cleanup?.speakerMuteRegions == [mute])
        for invalid in [
            SpeakerMuteRegion(speaker: speaker, alignmentRevision: 0, startFrame: 0, endFrame: 1),
            SpeakerMuteRegion(speaker: speaker, alignmentRevision: 1, startFrame: 2, endFrame: 2),
            SpeakerMuteRegion(speaker: speaker, alignmentRevision: 1, startFrame: -ManualEpisodeCut.frameLimit - 1, endFrame: 1),
            SpeakerMuteRegion(speaker: speaker, alignmentRevision: 1, startFrame: 0, endFrame: ManualEpisodeCut.frameLimit + 1),
        ] { #expect(!EpisodeCleanup(speakerMuteRegions: [invalid]).isValid) }
        #expect(!EpisodeCleanup(speakerMuteRegions: [mute, mute]).isValid)
    }

    @Test func omittedBoundariesMeanAutomaticFullRangeWithoutRewritingLegacyRecords() throws {
        let empty = EpisodeWorkingRange(alignmentRevision: 7)
        let automatic = EpisodeCleanup(workingRange: empty)
        #expect(!empty.hasExplicitBounds && automatic.explicitWorkingRange == nil)
        #expect(automatic.workingRange == empty)
        #expect(try JSONDecoder().decode(EpisodeCleanup.self, from: JSONEncoder().encode(automatic)) == automatic)
        for range in [
            EpisodeWorkingRange(alignmentRevision: 7, tracksIn: -2),
            EpisodeWorkingRange(alignmentRevision: 7, tracksOut: 12),
            EpisodeWorkingRange(alignmentRevision: 7, tracksIn: -2, tracksOut: 12),
        ] {
            #expect(range.hasExplicitBounds)
            #expect(EpisodeCleanup(workingRange: range).explicitWorkingRange == range)
        }
    }

    @Test func markersAreSharedNondestructiveAndResettable() throws {
        let episode = Episode(title: "Episode", sources: [SourceRecord(displayNameHint: "Original")])
        let original = ShowDocumentModel(show: Show(title: "Show"), episodes: [episode])
        let range = EpisodeWorkingRange(alignmentRevision: 1, tracksIn: 30, tracksOut: 120)
        let changed = try original.settingCleanup(EpisodeCleanup(workingRange: range), in: episode.id)
        #expect(changed.episodes[0].sources == original.episodes[0].sources)
        #expect(original.episodes[0].cleanup == nil)
        #expect(changed.episodes[0].cleanup?.workingRange == range)
        #expect(try changed.settingCleanup(nil, in: episode.id) == original)
        #expect(try JSONDecoder().decode(ShowDocumentModel.self, from: JSONEncoder().encode(changed)) == changed)
    }

    @Test func invalidMarkersAndPartialWordCoordinatesRefuse() throws {
        let episode = Episode(title: "Episode")
        let model = ShowDocumentModel(show: Show(title: "Show"), episodes: [episode])
        for range in [
            EpisodeWorkingRange(alignmentRevision: 0),
            EpisodeWorkingRange(alignmentRevision: 1, tracksIn: .nan),
            EpisodeWorkingRange(alignmentRevision: 1, tracksIn: 5, tracksOut: 5),
            EpisodeWorkingRange(alignmentRevision: 1, tracksIn: 10, tracksOut: 5),
        ] {
            #expect(!range.isValid)
            #expect(throws: DomainError.invalidCleanup) {
                try model.settingCleanup(EpisodeCleanup(workingRange: range), in: episode.id)
            }
        }
        #expect(TranscriptWord(text: "um").isValid)
        #expect(!TranscriptWord(text: "um", alignedStart: 1, alignedEnd: 2).isValid)
        #expect(!TranscriptWord(text: "").isValid)
        #expect(TranscriptWord(text: "um", sourceStartFrame: 16_000, sourceEndFrame: 32_000,
                               alignedStart: 2, alignedEnd: 3).isValid)
    }

    @Test func staleOriginsRemainInspectableAfterSourceRemoval() throws {
        let source = SourceID(), speaker = SpeakerID()
        let transcript = SpeakerTranscript(speaker: speaker,
            primary: ChannelReference(sourceID: source, statedChannel: 0), sourceRate: 16_000,
            sourceIdentity: String(repeating: "a", count: 64), alignmentRevision: 1,
            model: "test", workingRange: nil, words: [
                TranscriptWord(text: "um", sourceStartFrame: 16_000, sourceEndFrame: 20_000,
                               alignedStart: 1, alignedEnd: 1.25),
            ])
        let episode = Episode(title: "Episode", cleanup: EpisodeCleanup(transcripts: [transcript]).proposingFillers())
        let model = ShowDocumentModel(show: Show(title: "Show"), episodes: [episode])
        #expect(model.validationIssues().isEmpty, "Staleness is not structural corruption")
        #expect(episode.cleanup?.fillerReviews?.count == 1, "The removed source's original review remains inspectable")
        var duplicate = episode.cleanup!
        duplicate.transcripts.append(transcript)
        #expect(!duplicate.isValid)
    }

    private func transcript() -> SpeakerTranscript {
        SpeakerTranscript(speaker: SpeakerID(),
            primary: ChannelReference(sourceID: SourceID(), statedChannel: 0), sourceRate: 16_000,
            sourceIdentity: String(repeating: "a", count: 64), alignmentRevision: 1,
            model: "synthetic:captured-recipe", workingRange: nil, words: [
                TranscriptWord(text: " Um, ", sourceStartFrame: 16_000, sourceEndFrame: 20_000,
                               alignedStart: 1, alignedEnd: 1.25),
                TranscriptWord(text: "UH!", sourceStartFrame: 24_000, sourceEndFrame: 28_000,
                               alignedStart: 1.5, alignedEnd: 1.75),
                TranscriptWord(text: "erm"),
                TranscriptWord(text: "summer", sourceStartFrame: 32_000, sourceEndFrame: 36_000,
                               alignedStart: 2, alignedEnd: 2.25),
            ])
    }

    @Test func exactHesitationsProposeOnlyTimedWordsWithoutChangingRawData() throws {
        let transcript = transcript()
        let cleanup = EpisodeCleanup(transcripts: [transcript])
        let proposed = cleanup.proposingFillers()
        let reviews = try #require(proposed.fillerReviews)
        #expect(reviews.count == 2)
        #expect(reviews.allSatisfy { $0.isValid })
        #expect(proposed.transcripts == cleanup.transcripts)
        #expect(reviews.map(\.word?.text) == [" Um, ", "UH!"])
        #expect(reviews.allSatisfy { $0.bounds == $0.detectedBounds && $0.humanBounds == nil })
        #expect(reviews.allSatisfy { $0.transcriptID == transcript.id && $0.modelRecipe == transcript.model })
        #expect(proposed.proposingFillers() == proposed, "Repeated scans never duplicate or overwrite decisions")
        for text in ["um-hum", "uh huh", "like", "ergo", "uh2", "hmm"] {
            #expect(!FillerTimingReview.isHesitation(text))
        }
        for text in ["UM", "(uh)", "“Erm!”", "er…"] { #expect(FillerTimingReview.isHesitation(text)) }
    }

    @Test func humanBoundsAndRejectionsKeepTheDetectedReferenceAndRawTranscript() throws {
        var cleanup = EpisodeCleanup(transcripts: [transcript()]).proposingFillers()
        let original = cleanup
        cleanup.fillerReviews![0].humanBounds = FillerTimingBounds(sourceStartFrame: 15_840,
            sourceEndFrame: 20_320, alignedStart: 0.99, alignedEnd: 1.27)
        cleanup.fillerReviews![0].decision = .reviewed
        #expect(cleanup.fillerReviews![0].status == "Adjusted")
        #expect(cleanup.fillerReviews![0].detectedBounds == original.fillerReviews![0].detectedBounds)
        cleanup.fillerReviews![1].decision = .rejected
        #expect(cleanup.proposingFillers() == cleanup)
        #expect(cleanup.transcripts == original.transcripts)
        cleanup.fillerReviews![0].revertToDetected()
        #expect(cleanup.fillerReviews![0] == original.fillerReviews![0])
        cleanup.fillerReviews![0].decision = .reviewed
        #expect(cleanup.fillerReviews![0].status == "Reviewed unchanged")
        #expect(cleanup.isValid)
        #expect(try JSONDecoder().decode(EpisodeCleanup.self, from: JSONEncoder().encode(cleanup)) == cleanup)
    }

    @Test func replacedTranscriptRetainsStaleDecisionsWithoutRebindingByText() throws {
        var cleanup = EpisodeCleanup(transcripts: [transcript()]).proposingFillers()
        let old = try #require(cleanup.fillerReviews?.first)
        var replacement = cleanup.transcripts[0]
        #expect(old.matches(replacement))
        replacement.words[0].alignedStart = 0.9
        #expect(!old.matches(replacement), "Even same-ID word retiming invalidates the captured word")
        replacement = cleanup.transcripts[0]
        replacement.id = UUID()
        cleanup.transcripts = [replacement]
        cleanup = cleanup.proposingFillers()
        #expect(cleanup.fillerReviews?.count == 4)
        #expect(cleanup.fillerReviews?.first == old)
        #expect(!old.matches(replacement))
        cleanup.transcripts = []
        #expect(cleanup.isValid, "History remains structurally valid without its original transcript/source")
    }

    @Test func manualProposalsNeverFabricateDetectionsAndInvalidBoundsRefuse() throws {
        let transcript = transcript()
        let manual = FillerTimingReview(origin: .manual, speaker: transcript.speaker, primary: transcript.primary,
            sourceRate: transcript.sourceRate, sourceIdentity: transcript.sourceIdentity, alignmentRevision: 1,
            initialBounds: FillerTimingBounds(sourceStartFrame: 100, sourceEndFrame: 200,
                                            alignedStart: 0.00625, alignedEnd: 0.0125))
        #expect(manual.isValid && manual.detectedBounds == nil && manual.transcriptID == nil)
        var invalid = manual
        invalid.humanBounds = FillerTimingBounds(sourceStartFrame: 200, sourceEndFrame: 100,
                                               alignedStart: 0.02, alignedEnd: 0.01)
        #expect(!invalid.isValid)
        var cleanup = EpisodeCleanup(fillerReviews: [manual, manual])
        #expect(!cleanup.isValid)
        cleanup.fillerReviews = [invalid]
        #expect(!cleanup.isValid)
    }
}
