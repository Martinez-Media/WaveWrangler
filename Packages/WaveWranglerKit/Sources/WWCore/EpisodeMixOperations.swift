import Foundation

public struct MixerPreset: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public let name: String
    public let gainDB: Double
    public let pan: Double?
    public let inserts: [AudioUnitSlot]

    public init(name: String, gainDB: Double, pan: Double? = nil, inserts: [AudioUnitSlot]) {
        id = UUID()
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.gainDB = gainDB
        self.pan = pan
        self.inserts = inserts
    }

    public func freshInserts() -> [AudioUnitSlot] {
        inserts.map {
            var slot = $0
            slot.id = AudioUnitSlotID()
            return slot
        }
    }
}

public struct MixerPresetBank: Sendable, Equatable, Codable {
    public var presets: [MixerPreset] = []
    public var defaultID: UUID?
    public init() {}

    public var defaultPreset: MixerPreset? { presets.first { $0.id == defaultID } }

    func isValid(onMaster: Bool) -> Bool {
        presets.count <= 64 && Set(presets.map(\.id)).count == presets.count
            && Set(presets.map { $0.name.lowercased() }).count == presets.count
            && (defaultID == nil || defaultPreset != nil)
            && presets.reduce(0, { $0 + $1.inserts.reduce(0, { $0 + ($1.documentState?.count ?? 0) }) }) <= 32 * 1024 * 1024
            && presets.allSatisfy {
                !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.name.utf8.count <= 128
                    && ($0.pan == nil) == onMaster
                    && EpisodeMixState.isValidGain($0.gainDB)
                    && ($0.pan.map { (-1...1).contains($0) } ?? true)
                    && MixerInsertRack.isValid($0.inserts)
            }
    }
}

extension ShowDocumentModel {
    public func mixerPresets(for speaker: SpeakerID?) -> MixerPresetBank {
        if let speaker { return self.speaker(speaker)?.mixerPresets ?? .init() }
        return show.masterMixerPresets ?? .init()
    }

    public func settingMixerPresets(_ bank: MixerPresetBank, for speaker: SpeakerID?) throws(DomainError) -> Self {
        guard schemaVersion == SchemaVersion.show, bank.isValid(onMaster: speaker == nil) else {
            throw .invalidMix("Use a unique preset name (up to 128 bytes) and keep the bank within 64 presets and 32 MiB of plug-in state.")
        }
        var result = self
        let value = bank.presets.isEmpty ? nil : bank
        if let speaker {
            guard let index = speakers.firstIndex(where: { $0.id == speaker }) else { throw .speakerNotFound(speaker) }
            result.speakers[index].mixerPresets = value
        } else {
            result.show.masterMixerPresets = value
        }
        guard !result.hasInvalidMixerPresets(schema: schemaVersion) else {
            throw .invalidMix("The show exceeds its total mixer preset storage limit.")
        }
        return result
    }

    public func applyingMixerPreset(_ id: UUID, for speaker: SpeakerID?, in episode: EpisodeID) throws(DomainError) -> Self {
        guard let preset = mixerPresets(for: speaker).presets.first(where: { $0.id == id }) else {
            throw .invalidMix("This preset no longer exists.")
        }
        if let speaker, let pan = preset.pan {
            return try settingSpeakerMix(.init(speaker: speaker, gainDB: preset.gainDB, pan: pan,
                                                inserts: preset.freshInserts()), in: episode)
        }
        guard speaker == nil else { throw .invalidMix("This preset does not match the mixer strip.") }
        return try settingMasterMix(.init(gainDB: preset.gainDB, inserts: preset.freshInserts()), in: episode)
    }

    func hasInvalidMixerPresets(schema: Int) -> Bool {
        let banks = [show.masterMixerPresets].compactMap { $0 } + speakers.compactMap(\.mixerPresets)
        return (schema < 16 && !banks.isEmpty) || show.masterMixerPresets?.isValid(onMaster: true) == false
            || speakers.contains { $0.mixerPresets?.isValid(onMaster: false) == false }
            || banks.flatMap(\.presets).flatMap(\.inserts).reduce(0, { $0 + ($1.documentState?.count ?? 0) }) > 32 * 1024 * 1024
    }

    func inheritSpeakerMixerDefaults(in episode: inout Episode, excluding existing: Set<SpeakerID> = []) {
        for assignment in episode.speakerAssignments where !existing.contains(assignment.speakerID) {
            let id = assignment.speakerID
            guard episode.mix?.speakers.contains(where: { $0.speaker == id }) != true,
                  let preset = speaker(id)?.mixerPresets?.defaultPreset, let pan = preset.pan else { continue }
            if episode.mix == nil { episode.mix = .init() }
            episode.mix?.speakers.append(.init(speaker: id, gainDB: preset.gainDB, pan: pan, inserts: preset.freshInserts()))
        }
    }
}

extension ShowDocumentModel {
    /// Atomic replacement for preset/state recall. Pure edits leave history registration to the shared store.
    public func settingMix(_ mix: EpisodeMixState?, in episodeID: EpisodeID) throws(DomainError) -> Self {
        guard let index = episodes.firstIndex(where: { $0.id == episodeID }) else { throw .episodeNotFound(episodeID) }
        if let issue = mix?.validationIssues(in: episodes[index]).first { throw .invalidMix(issue.detail) }
        var result = self
        result.episodes[index].mix = mix
        return result
    }

    /// A zero-dB edit removes only this key. Switching Primaries never moves or copies input gain.
    public func settingInputGain(_ gainDB: Double, for channel: ChannelReference,
                                 in episodeID: EpisodeID) throws(DomainError) -> Self {
        guard let episode = episode(episodeID) else { throw .episodeNotFound(episodeID) }
        guard let source = episode.source(channel.sourceID) else { throw .sourceNotFound(channel.sourceID) }
        guard source.isRecording else { throw .sourceIsNotRecording(source.id) }
        guard let index = channel.channel.value, index >= 0 else { throw .invalidChannel(channel) }
        if let count = source.observations.channelCount.value, index >= count {
            throw .channelOutOfRange(channel, channelCount: count)
        }
        guard EpisodeMixState.isValidGain(gainDB) else { throw .invalidMix("Input gain must be finite and within -96...24 dB.") }
        var mix = episode.mix ?? EpisodeMixState()
        if let gainIndex = mix.inputGains.firstIndex(where: { $0.reference == channel }) {
            if gainDB == 0 {
                mix.inputGains.remove(at: gainIndex)
            } else {
                mix.inputGains[gainIndex].gainDB = gainDB
            }
        } else if gainDB != 0 {
            mix.inputGains.append(RecordingInputGain(source: channel.sourceID, channel: index, gainDB: gainDB))
        }
        if episode.mix == nil, mix == EpisodeMixState() { return self }
        return try settingMix(mix, in: episodeID)
    }

    /// Replacing a strip preserves every other speaker, all recording gains, and Master.
    /// Ordered inserts may be added, removed, reordered, bypassed, or recalled in one normal undoable edit.
    public func settingSpeakerMix(_ state: SpeakerMixState, in episodeID: EpisodeID) throws(DomainError) -> Self {
        guard speaker(state.speaker) != nil else { throw .speakerNotFound(state.speaker) }
        guard let episode = episode(episodeID) else { throw .episodeNotFound(episodeID) }
        guard episode.assignment(for: state.speaker) != nil else { throw .speakerNotFound(state.speaker) }
        var mix = episode.mix ?? EpisodeMixState()
        if let index = mix.speakers.firstIndex(where: { $0.speaker == state.speaker }) {
            mix.speakers[index] = state
        } else if state != SpeakerMixState(speaker: state.speaker) {
            mix.speakers.append(state)
        }
        if episode.mix == nil, mix == EpisodeMixState() { return self }
        return try settingMix(mix, in: episodeID)
    }

    public func settingMasterMix(_ state: MasterMixState, in episodeID: EpisodeID) throws(DomainError) -> Self {
        guard let episode = episode(episodeID) else { throw .episodeNotFound(episodeID) }
        var mix = episode.mix ?? EpisodeMixState()
        mix.master = state
        if episode.mix == nil, mix == EpisodeMixState() { return self }
        return try settingMix(mix, in: episodeID)
    }
}
