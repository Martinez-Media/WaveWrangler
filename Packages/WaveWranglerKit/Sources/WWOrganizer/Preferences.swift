import Foundation
import WWCore

/// App-level `UserDefaults` keys. Persistence and source lanes read these; the Settings window writes them.
///
/// A missing key always means the product default (see `AppPreferences`), so readers never depend on
/// `register(defaults:)` having run first.
public enum PreferenceKey {
    /// Bool. "Save changes automatically". Default **true** (autosave ON).
    public static let autosaveEnabled = "WWAutosaveEnabled"
    /// Bool. "Download sources automatically". Default **true** (source downloads ON).
    public static let downloadSourcesAutomatically = "WWDownloadSourcesAutomatically"
    /// Int percent, one of `TextSize.allowedPercents`. Default **100**.
    public static let textSizePercent = "WWTextSizePercent"
    /// String raw value of the last Settings pane shown.
    public static let settingsLastPane = "WWSettingsLastPane"
    /// String raw value of the app-wide pinned local Whisper model.
    public static let whisperModel = "WWSelectedWhisperModel"
    /// Int, 1...4. App-wide concurrent Primary transcriptions; default 1.
    public static let transcriptionWorkers = "WWTranscriptionWorkers"
    public static let transcriptionBackend = "WWTranscriptionBackend"
    public static let transcriptionThreads = "WWTranscriptionThreads"
    public static let editingPlaybackPolicy = "WWEditingPlaybackPolicy"
    public static let timelineJumpSeconds = "WWTimelineJumpSeconds"
    public static let cutJumpBackSeconds = "WWCutJumpBackSeconds"
    public static let autoplayAfterCut = "WWAutoplayAfterCut"
    public static let autoInputGainTargetDBFS = "WWAutoInputGainTargetDBFS"
    public static let workspacesInSeparateWindows = "WWWorkspacesInSeparateWindows"
    public static let fillerWords = "WWFillerWords"
}

/// Typed accessor over a `UserDefaults` store with the product defaults applied.
public struct AppPreferences {
    public static let defaultAutosaveEnabled = true
    public static let defaultDownloadSourcesAutomatically = true
    public static let defaultCutJumpBackSeconds = 0.5
    public static let cutJumpBackRange: ClosedRange<Double> = 0...30

    /// Values for `UserDefaults.register(defaults:)`.
    public static var registrationDefaults: [String: Any] {
        [
            PreferenceKey.autosaveEnabled: defaultAutosaveEnabled,
            PreferenceKey.downloadSourcesAutomatically: defaultDownloadSourcesAutomatically,
            PreferenceKey.textSizePercent: TextSize.actual.percent,
            PreferenceKey.editingPlaybackPolicy: EditingPlaybackPolicy.muteNonPrimaries.rawValue,
            PreferenceKey.timelineJumpSeconds: TimelineJumpInterval.five.rawValue,
            PreferenceKey.cutJumpBackSeconds: defaultCutJumpBackSeconds,
            PreferenceKey.autoplayAfterCut: false,
            PreferenceKey.autoInputGainTargetDBFS: AutoInputGainTarget.defaultDBFS,
        ]
    }

    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func fillerWords() throws -> FillerWords {
        guard let stored = defaults.object(forKey: PreferenceKey.fillerWords) else { return .defaults }
        guard let words = stored as? [String] else { throw DomainError.invalidFillerWords }
        let value = try FillerWords(words)
        guard value.words == words else { throw DomainError.invalidFillerWords }
        return value
    }

    public func setFillerWords(_ value: FillerWords) throws(DomainError) {
        guard value.isValid else { throw .invalidFillerWords }
        defaults.set(value.words, forKey: PreferenceKey.fillerWords)
    }

    public var autosaveEnabled: Bool {
        get { defaults.object(forKey: PreferenceKey.autosaveEnabled) as? Bool ?? Self.defaultAutosaveEnabled }
        nonmutating set { defaults.set(newValue, forKey: PreferenceKey.autosaveEnabled) }
    }

    public var workspacesInSeparateWindows: Bool {
        get { defaults.object(forKey: PreferenceKey.workspacesInSeparateWindows) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: PreferenceKey.workspacesInSeparateWindows) }
    }

    public var downloadSourcesAutomatically: Bool {
        get {
            defaults.object(forKey: PreferenceKey.downloadSourcesAutomatically) as? Bool
                ?? Self.defaultDownloadSourcesAutomatically
        }
        nonmutating set { defaults.set(newValue, forKey: PreferenceKey.downloadSourcesAutomatically) }
    }

    public var textSize: TextSize {
        get { TextSize(storedPercent: defaults.object(forKey: PreferenceKey.textSizePercent) as? Int) }
        nonmutating set { defaults.set(newValue.percent, forKey: PreferenceKey.textSizePercent) }
    }

    public var editingPlaybackPolicy: EditingPlaybackPolicy {
        get {
            defaults.string(forKey: PreferenceKey.editingPlaybackPolicy)
                .flatMap(EditingPlaybackPolicy.init(rawValue:)) ?? .muteNonPrimaries
        }
        nonmutating set { defaults.set(newValue.rawValue, forKey: PreferenceKey.editingPlaybackPolicy) }
    }

    public var timelineJumpInterval: TimelineJumpInterval {
        get {
            (defaults.object(forKey: PreferenceKey.timelineJumpSeconds) as? Int)
                .flatMap(TimelineJumpInterval.init(rawValue:)) ?? .five
        }
        nonmutating set { defaults.set(newValue.rawValue, forKey: PreferenceKey.timelineJumpSeconds) }
    }

    public var autoInputGainTargetDBFS: Double {
        get {
            guard let value = defaults.object(forKey: PreferenceKey.autoInputGainTargetDBFS) as? Double,
                  AutoInputGainTarget.isValid(value) else { return AutoInputGainTarget.defaultDBFS }
            return value
        }
        nonmutating set { defaults.set(newValue, forKey: PreferenceKey.autoInputGainTargetDBFS) }
    }

    public var autoplayAfterCut: Bool {
        get { defaults.object(forKey: PreferenceKey.autoplayAfterCut) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: PreferenceKey.autoplayAfterCut) }
    }

    public var cutJumpBackSeconds: Double {
        get {
            guard let value = defaults.object(forKey: PreferenceKey.cutJumpBackSeconds) as? Double,
                  Self.cutJumpBackRange.contains(value) else { return Self.defaultCutJumpBackSeconds }
            return value
        }
        nonmutating set { defaults.set(newValue, forKey: PreferenceKey.cutJumpBackSeconds) }
    }
}

public enum TimelineJumpInterval: Int, Sendable, CaseIterable {
    case one = 1, two = 2, five = 5, ten = 10, fifteen = 15, thirty = 30

    public var seconds: Double { Double(rawValue) }
}

/// In-app text size (CMD-20). macOS has no Dynamic Type, so WaveWrangler scales its own text 100%–200%.
public struct TextSize: Hashable, Sendable, Comparable, CustomStringConvertible {
    public static let allowedPercents = [100, 125, 150, 175, 200]
    public static let actual = TextSize(percent: 100)
    public static let all = allowedPercents.map { TextSize(percent: $0) }

    public let percent: Int

    private init(percent: Int) {
        self.percent = percent
    }

    /// Snaps an arbitrary stored value to the nearest allowed step; `nil` or garbage gives 100%.
    public init(storedPercent: Int?) {
        guard let storedPercent else {
            self = .actual
            return
        }
        let nearest = Self.allowedPercents.min { abs($0 - storedPercent) < abs($1 - storedPercent) } ?? 100
        self.init(percent: nearest)
    }

    public var scale: Double { Double(percent) / 100 }
    public var description: String { "\(percent)%" }

    public var bigger: TextSize? {
        Self.allowedPercents.first { $0 > percent }.map { TextSize(percent: $0) }
    }

    public var smaller: TextSize? {
        Self.allowedPercents.last { $0 < percent }.map { TextSize(percent: $0) }
    }

    public static func < (lhs: TextSize, rhs: TextSize) -> Bool { lhs.percent < rhs.percent }

    /// Point size for a base macOS text style size (e.g. body 13 pt) at this scale.
    public func pointSize(forBase base: Double) -> Double { (base * scale).rounded() }
}

/// Settings panes (commands-keyboard §7).
public enum SettingsPane: String, CaseIterable, Sendable {
    case general
    case workspace
    case editing
    case sources
    case transcription

    public var title: String {
        switch self {
        case .general: "General"
        case .workspace: "Workspace"
        case .editing: "Editing & Playback"
        case .sources: "Sources & Audio"
        case .transcription: "Transcription"
        }
    }

    public var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .workspace: "macwindow.on.rectangle"
        case .editing: "scissors"
        case .sources: "music.mic"
        case .transcription: "waveform"
        }
    }
}

/// Exact Settings wording (commands-keyboard §7, states-and-recovery §6).
public enum SettingsWording {
    public static let autosaveTitle = "Save changes automatically"
    public static let autosaveOnCaption =
        "WaveWrangler saves your changes as you work. You can also choose File › Save at any time."
    public static let autosaveOffCaption =
        "Changes are saved only when you choose File › Save (⌘S). WaveWrangler will ask before closing a show with unsaved changes."
    public static let textSizeTitle = "Text size"
    public static let textSizeCaption = "Makes text in WaveWrangler windows larger. Also in View › Text Size."
    public static let downloadTitle = "Download sources automatically"
    public static let downloadOnCaption =
        "WaveWrangler asks your cloud service to download sources that aren't on this Mac so they're ready for later steps. Downloads use disk space."
    public static let downloadOffCaption =
        "WaveWrangler uses only file names and file details. It doesn't open, read, preview or download source files. You can still download one source at a time with Source › Download."

    public static func autosaveCaption(enabled: Bool) -> String {
        enabled ? autosaveOnCaption : autosaveOffCaption
    }

    public static func downloadCaption(enabled: Bool) -> String {
        enabled ? downloadOnCaption : downloadOffCaption
    }

    /// New Show save-panel accessory text (commands-keyboard §2, File › New Show…).
    public static func newShowAccessory(autosaveEnabled: Bool) -> String {
        autosaveEnabled
            ? "Autosave is On. You can change this in Settings."
            : "Autosave is Off. Use File › Save to save changes."
    }
}
