import Foundation

/// Schema versions of WaveWrangler's canonical documents.
///
/// Bump a version only together with an explicit migration from every supported older version.
/// Readers refuse versions newer than they support (no edit, save or downsave).
public enum SchemaVersion {
    /// Canonical portable show document payload (`ShowDocumentModel`).
    /// Schema 14 is the oldest supported package model. Pre-container show schemas are retired.
    /// Schema 15 adds inherited filler-word configuration and captured detector vocabularies.
    /// An embedded map's `timeMapSchemaVersion` is part of this schema: a time-map schema bump requires a show
    /// schema bump (pinned by `AlignmentPersistenceTests.schemaVersionsArePinned`).
    /// Schema 16 adds portable mixer presets and defaults.
    /// Schema 17 adds phrase vocabularies and multi-word filler provenance.
    /// Schema 18 preserves punctuation tokens in flexible phrase matches.
    public static let show = 18
    /// Canonical library document payload (`LibraryModel`).
    /// 2: adds `libraryID`. Schema 1 libraries are upgraded with a derived, stable ID (see WWPersistence
    /// `LibraryCoder`); the original bytes are kept as a backup before the first schema 2 publication.
    public static let library = 2
}

/// The complete canonical value of one portable show document.
///
/// Everything a user would lose if the file were lost lives here: the show, all of its episodes, recorder
/// groups, logical source records, speakers, human corrections/decisions and the named edit history.
/// Device-local access records (bookmarks, location hints, availability observations) and derived
/// indexes/caches are deliberately *not* part of this value.
public struct ShowDocumentModel: Sendable, Equatable, Codable {
    public var schemaVersion: Int
    public var show: Show
    public var speakers: [Speaker]
    public var episodes: [Episode]
    public var history: EditHistory

    public init(
        schemaVersion: Int = SchemaVersion.show,
        show: Show,
        speakers: [Speaker] = [],
        episodes: [Episode] = [],
        history: EditHistory = EditHistory()
    ) {
        self.schemaVersion = schemaVersion
        self.show = show
        self.speakers = speakers
        self.episodes = episodes
        self.history = history
    }

    /// A new, empty untitled show.
    public static func untitled(id: ShowID = ShowID(), title: String = "Untitled Show") -> ShowDocumentModel {
        ShowDocumentModel(show: Show(id: id, title: title))
    }

    public func episode(_ id: EpisodeID) -> Episode? {
        episodes.first { $0.id == id }
    }

    public func speaker(_ id: SpeakerID) -> Speaker? {
        speakers.first { $0.id == id }
    }
}

public struct Show: Sendable, Equatable, Codable, Identifiable {
    public var id: ShowID
    public var title: String
    public var notes: String
    public var profile: ShowProfile?
    public var publication: PublicationMetadata?
    public var fillerWords: FillerWords?
    public var masterMixerPresets: MixerPresetBank?

    public init(id: ShowID = ShowID(), title: String, notes: String = "", profile: ShowProfile? = nil,
                publication: PublicationMetadata? = nil, fillerWords: FillerWords? = nil) {
        self.id = id
        self.title = title
        self.notes = notes
        self.profile = profile
        self.publication = publication
        self.fillerWords = fillerWords
    }
}

/// A person who speaks on the show. Per-episode source/channel assignments live in
/// `Episode.speakerAssignments` so that an episode is self-contained.
public struct Speaker: Sendable, Equatable, Codable, Identifiable {
    public var id: SpeakerID
    public var name: String
    public var notes: String
    public var appearance: SpeakerAppearance?
    public var fillerWords: FillerWords?
    public var mixerPresets: MixerPresetBank?

    public init(id: SpeakerID = SpeakerID(), name: String, notes: String = "", appearance: SpeakerAppearance? = nil,
                fillerWords: FillerWords? = nil) {
        self.id = id
        self.name = name
        self.notes = notes
        self.appearance = appearance
        self.fillerWords = fillerWords
    }
}
