import Foundation

/// A bounded vocabulary of whole words and phrases. Empty disables suggestions.
public struct FillerWords: Sendable, Equatable, Codable {
    public let words: [String]

    public static let defaults = Self(canonicalWords: ["er", "erm", "uh", "um"])

    private init(canonicalWords: [String]) { words = canonicalWords }

    private enum CodingKeys: String, CodingKey { case words }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        words = try container.decode([String].self, forKey: .words)
        guard isValid else {
            throw DecodingError.dataCorruptedError(forKey: .words, in: container,
                debugDescription: "Filler entries must be a sorted unique list of up to 128 normalized words or phrases.")
        }
    }

    public init(_ words: [String]) throws(DomainError) {
        let canonical = Array(Set(words.map(Self.matchingText))).sorted()
        self.init(canonicalWords: canonical)
        guard isValid else { throw .invalidFillerWords }
    }

    public init(text: String) throws(DomainError) {
        guard text.utf8.count <= 16_384 else { throw .invalidFillerWords }
        try self.init(text.components(separatedBy: .newlines.union(CharacterSet(charactersIn: ",")))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    public var isValid: Bool {
        words.count <= 128 && words == Array(Set(words)).sorted()
            && words.allSatisfy {
                !$0.isEmpty && $0.utf8.count <= 64 && $0 == Self.normalized($0)
                    && $0.unicodeScalars.allSatisfy { $0 == " " || CharacterSet.letters.union(.nonBaseCharacters).contains($0) }
            }
    }

    public func contains(_ text: String) -> Bool { words.contains(Self.matchingText(text)) }
    public var hasPhrases: Bool { words.contains { $0.contains(" ") } }

    private static let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        .union(.symbols).union(.controlCharacters)

    public static func matchingText(_ text: String) -> String {
        text.unicodeScalars.split(whereSeparator: separators.contains).map(String.init).joined(separator: " ")
            .lowercased(with: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping
    }

    fileprivate static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .lowercased(with: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping
    }
}

extension ShowDocumentModel {
    public func fillerWords(for speaker: SpeakerID, appDefaults: FillerWords) -> FillerWords {
        self.speaker(speaker)?.fillerWords ?? show.fillerWords ?? appDefaults
    }

    public func settingFillerWords(_ words: FillerWords?, for speaker: SpeakerID? = nil) throws(DomainError) -> Self {
        guard schemaVersion == SchemaVersion.show, words?.isValid != false else { throw .invalidFillerWords }
        var result = self
        if let speaker {
            guard let index = speakers.firstIndex(where: { $0.id == speaker }) else { throw .speakerNotFound(speaker) }
            result.speakers[index].fillerWords = words
        } else {
            result.show.fillerWords = words
        }
        return result
    }
}

/// Audible-word timing for human review, never an editorial cut interval.
public struct FillerTimingBounds: Sendable, Equatable, Codable {
    public let sourceStartFrame: Int64
    public let sourceEndFrame: Int64
    public let alignedStart: Double
    public let alignedEnd: Double

    public init(sourceStartFrame: Int64, sourceEndFrame: Int64, alignedStart: Double, alignedEnd: Double) {
        self.sourceStartFrame = sourceStartFrame
        self.sourceEndFrame = sourceEndFrame
        self.alignedStart = alignedStart
        self.alignedEnd = alignedEnd
    }

    public init?(word: TranscriptWord) {
        guard word.isValid, let a = word.sourceStartFrame, let b = word.sourceEndFrame,
              let start = word.alignedStart, let end = word.alignedEnd else { return nil }
        self.init(sourceStartFrame: a, sourceEndFrame: b, alignedStart: start, alignedEnd: end)
    }

    public var isValid: Bool {
        sourceStartFrame >= 0 && sourceEndFrame > sourceStartFrame && sourceEndFrame <= 192_000 * 86_400
            && alignedStart.isFinite && alignedEnd.isFinite
            && abs(alignedStart) <= 86_400 && abs(alignedEnd) <= 86_400 && alignedEnd > alignedStart
    }
}

public enum FillerReviewOrigin: String, Sendable, Codable { case detected, manual }
public enum FillerReviewDecision: String, Sendable, Codable { case pending, reviewed, rejected }

/// Captured origins remain immutable even after the live transcript, source or accepted map is replaced.
/// Human judgments are reference data, not phonetic ground truth or cut authorization.
public struct FillerTimingReview: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public let origin: FillerReviewOrigin
    public let speaker: SpeakerID
    public let primary: ChannelReference
    public let sourceRate: Int
    public let sourceIdentity: String
    public let alignmentRevision: Int
    public let transcriptID: UUID?
    public let word: TranscriptWord?
    public let phraseWords: [TranscriptWord]?
    public let modelRecipe: String?
    public let analyzedRange: EpisodeWorkingRange?
    public let detectorRecipe: String?
    public let detectorWords: FillerWords?
    public let initialBounds: FillerTimingBounds
    public let detectedBounds: FillerTimingBounds?
    public var humanBounds: FillerTimingBounds?
    public var decision: FillerReviewDecision

    public init(id: UUID = UUID(), origin: FillerReviewOrigin, speaker: SpeakerID,
                primary: ChannelReference, sourceRate: Int, sourceIdentity: String, alignmentRevision: Int,
                transcriptID: UUID? = nil, word: TranscriptWord? = nil, phraseWords: [TranscriptWord]? = nil, modelRecipe: String? = nil,
                analyzedRange: EpisodeWorkingRange? = nil, detectorRecipe: String? = nil, detectorWords: FillerWords? = nil,
                initialBounds: FillerTimingBounds, detectedBounds: FillerTimingBounds? = nil,
                humanBounds: FillerTimingBounds? = nil, decision: FillerReviewDecision = .pending) {
        self.id = id
        self.origin = origin
        self.speaker = speaker
        self.primary = primary
        self.sourceRate = sourceRate
        self.sourceIdentity = sourceIdentity
        self.alignmentRevision = alignmentRevision
        self.transcriptID = transcriptID
        self.word = word
        self.phraseWords = phraseWords
        self.modelRecipe = modelRecipe
        self.analyzedRange = analyzedRange
        self.detectorRecipe = detectorRecipe
        self.detectorWords = detectorWords
        self.initialBounds = initialBounds
        self.detectedBounds = detectedBounds
        self.humanBounds = humanBounds
        self.decision = decision
    }

    public var bounds: FillerTimingBounds { humanBounds ?? initialBounds }
    public var detectedText: String? { phraseWords?.map(\.text).joined(separator: " ") ?? word?.text }
    public var isAdjusted: Bool { humanBounds.map { $0 != initialBounds } ?? false }
    public var retainsUserJudgment: Bool {
        origin == .manual || decision != .pending || humanBounds != nil
    }

    /// Suppression identifies a source event, not a new transcript-word association.
    public func coversSameEvent(as other: Self) -> Bool {
        speaker == other.speaker && primary == other.primary && sourceRate == other.sourceRate
            && sourceIdentity == other.sourceIdentity && alignmentRevision == other.alignmentRevision
            && (Self.overlaps(initialBounds, other.initialBounds) || Self.overlaps(bounds, other.initialBounds))
    }

    private static func overlaps(_ a: FillerTimingBounds, _ b: FillerTimingBounds) -> Bool {
        a.sourceStartFrame < b.sourceEndFrame && b.sourceStartFrame < a.sourceEndFrame
    }
    public var status: String {
        if decision == .rejected { return "Not a filler" }
        if decision == .pending { return origin == .manual ? "Manual · pending" : "Pending" }
        if origin == .manual { return "Manual · reviewed" }
        return isAdjusted ? "Adjusted" : "Reviewed unchanged"
    }

    public var isValid: Bool {
        guard (8000...192000).contains(sourceRate), alignmentRevision > 0,
              primary.channel.value.map({ $0 >= 0 }) == true,
              sourceIdentity.count == 64, sourceIdentity.allSatisfy(\.isHexDigit),
              initialBounds.isValid, humanBounds?.isValid != false,
              word?.isValid != false, analyzedRange?.isValid != false,
              analyzedRange.map({ $0.alignmentRevision == alignmentRevision }) != false,
              modelRecipe.map({ !$0.isEmpty && $0.utf8.count <= 256 }) != false,
              (transcriptID == nil) == (modelRecipe == nil),
              word == nil || transcriptID != nil else { return false }
        switch origin {
        case .detected:
            if detectorRecipe == Self.phraseDetectorVersion || detectorRecipe == Self.flexiblePhraseDetectorVersion {
                guard let word, let detectorWords, detectorWords.hasPhrases else { return false }
                let captured = phraseWords ?? [word]
                let flexible = detectorRecipe == Self.flexiblePhraseDetectorVersion
                guard let bounds = Self.phraseBounds(captured, flexible: flexible) else { return false }
                let text = flexible ? FillerWords.matchingText(captured.map(\.text).joined(separator: " "))
                    : captured.map { FillerWords.normalized($0.text) }.joined(separator: " ")
                guard captured.first == word, text.contains(" ") == (phraseWords != nil),
                      detectorWords.words.contains(text) else { return false }
                return transcriptID != nil && bounds == initialBounds && detectedBounds == bounds
            }
            guard phraseWords == nil else { return false }
            let recognized: Bool
            if detectorRecipe == Self.detectorVersion, detectorWords == nil {
                recognized = Self.isHesitation(word?.text ?? "")
            } else if detectorRecipe == Self.configuredDetectorVersion, let detectorWords, detectorWords.isValid {
                recognized = !detectorWords.hasPhrases && detectorWords.words.contains(FillerWords.normalized(word?.text ?? ""))
            } else {
                recognized = false
            }
            return transcriptID != nil && recognized
                && word.flatMap(FillerTimingBounds.init(word:)) == detectedBounds
                && detectedBounds == initialBounds
        case .manual:
            return phraseWords == nil && detectedBounds == nil && detectorRecipe == nil && detectorWords == nil
        }
    }

    public mutating func revertToDetected() {
        guard let detectedBounds else { return }
        humanBounds = nil
        decision = .pending
        assert(bounds == detectedBounds)
    }

    public static let detectorVersion = "exact-hesitations/1:um,uh,erm,er"
    public static let configuredDetectorVersion = "configured-whole-words/2"
    public static let phraseDetectorVersion = "configured-filler-phrases/3"
    public static let flexiblePhraseDetectorVersion = "configured-filler-phrases/4"

    private static func phraseBounds(_ words: [TranscriptWord], flexible: Bool) -> FillerTimingBounds? {
        guard (1...32).contains(words.count), Set(words.map(\.id)).count == words.count else { return nil }
        // Keep punctuation tokens for transcript identity, but never use them to bridge a pause.
        let spoken = flexible ? words.filter { !FillerWords.matchingText($0.text).isEmpty } : words
        guard spoken.first == words.first, spoken.last == words.last, words.allSatisfy(\.isValid) else { return nil }
        let bounds = spoken.compactMap(FillerTimingBounds.init(word:))
        guard bounds.count == spoken.count, let first = bounds.first, let last = bounds.last,
              zip(bounds, bounds.dropFirst()).allSatisfy({ a, b in
                  b.sourceStartFrame >= a.sourceStartFrame && b.sourceEndFrame > a.sourceEndFrame
                      && b.alignedStart >= a.alignedStart && b.alignedEnd > a.alignedEnd
                      && b.alignedStart - a.alignedEnd <= 0.5
              }) else { return nil }
        return .init(sourceStartFrame: first.sourceStartFrame, sourceEndFrame: last.sourceEndFrame,
                     alignedStart: first.alignedStart, alignedEnd: last.alignedEnd)
    }

    public static func isHesitation(_ text: String) -> Bool {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        return ["um", "uh", "erm", "er"].contains(token)
    }

    public static func detections(in transcript: SpeakerTranscript, words: FillerWords = .defaults) -> [Self] {
        guard transcript.isValid, words.isValid else { return [] }
        let phrases = words.words.filter { $0.contains(" ") }
        let prefixes = Set(phrases.flatMap { phrase in phrase.indices.filter { phrase[$0] == " " }.map { String(phrase[..<$0]) } })
        let vocabulary = Set(words.words)
        var result: [Self] = []
        var index = 0
        while index < transcript.words.count {
            let word = transcript.words[index]
            var best: (bounds: FillerTimingBounds, phrase: [TranscriptWord]?, count: Int)?
            if phrases.isEmpty {
                if vocabulary.contains(FillerWords.normalized(word.text)), let bounds = FillerTimingBounds(word: word) {
                    best = (bounds, nil, 1)
                }
            } else {
                var text = ""
                for end in index..<min(index + 32, transcript.words.count) {
                    let part = FillerWords.matchingText(transcript.words[end].text)
                    if part.isEmpty {
                        if end == index { break }
                        continue
                    }
                    text += (text.isEmpty ? "" : " ") + part
                    guard text.utf8.count <= 64 else { break }
                    if vocabulary.contains(text) {
                        let captured = Array(transcript.words[index...end])
                        guard let bounds = phraseBounds(captured, flexible: true) else { break }
                        best = (bounds, text.contains(" ") ? captured : nil, captured.count)
                    }
                    if !prefixes.contains(text) { break }
                }
            }
            guard let best else { index += 1; continue }
            result.append(Self(origin: .detected, speaker: transcript.speaker, primary: transcript.primary,
                sourceRate: transcript.sourceRate, sourceIdentity: transcript.sourceIdentity,
                alignmentRevision: transcript.alignmentRevision, transcriptID: transcript.id, word: word, phraseWords: best.phrase,
                modelRecipe: transcript.model, analyzedRange: transcript.workingRange,
                detectorRecipe: phrases.isEmpty ? configuredDetectorVersion : flexiblePhraseDetectorVersion, detectorWords: words,
                initialBounds: best.bounds, detectedBounds: best.bounds))
            index += best.count
        }
        return result
    }

    /// Does not rebind by text or proximity when a transcript is replaced.
    public func matches(_ transcript: SpeakerTranscript) -> Bool {
        guard matchesOrigin(of: transcript) else { return false }
        if let phraseWords, let first = phraseWords.first, let index = transcript.words.firstIndex(of: first) {
            return transcript.words.dropFirst(index).prefix(phraseWords.count).elementsEqual(phraseWords)
        }
        return phraseWords == nil && word.map { transcript.words.contains($0) } != false
    }

    public func matchesOrigin(of transcript: SpeakerTranscript) -> Bool {
        transcriptID == transcript.id && speaker == transcript.speaker && primary == transcript.primary
            && sourceRate == transcript.sourceRate && sourceIdentity == transcript.sourceIdentity
            && alignmentRevision == transcript.alignmentRevision && modelRecipe == transcript.model
            && analyzedRange == transcript.workingRange
    }
}
