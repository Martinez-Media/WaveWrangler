import AppKit
import Observation
import OSLog
import SwiftUI
import WWCore
import WWOrganizer

/// Live, observable view of the app preferences. Writes go straight to `UserDefaults` under the
/// documented `PreferenceKey`s, which the persistence and source lanes read. Settings changes are not
/// undoable (commands-keyboard §3).
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private let defaults: UserDefaults
    static let controlBarKey = "WWEpisodeControlBar"
    private(set) var controlBarError: String?
    private(set) var fillerWords: FillerWords?
    private(set) var fillerWordsError: String?
    var controlBar = ControlBarConfiguration() {
        didSet {
            guard controlBar != oldValue else { return }
            do {
                guard controlBar.isValid else { throw CocoaError(.coderInvalidValue) }
                defaults.set(try JSONEncoder().encode(controlBar), forKey: Self.controlBarKey)
                controlBarError = nil
            } catch { reportControlBarError(error) }
        }
    }

    var autosaveEnabled: Bool {
        didSet { if preferences.autosaveEnabled != autosaveEnabled { preferences.autosaveEnabled = autosaveEnabled } }
    }

    var downloadSourcesAutomatically: Bool {
        didSet {
            if preferences.downloadSourcesAutomatically != downloadSourcesAutomatically {
                preferences.downloadSourcesAutomatically = downloadSourcesAutomatically
            }
        }
    }

    var textSize: TextSize {
        didSet { if preferences.textSize != textSize { preferences.textSize = textSize } }
    }

    var workspacesInSeparateWindows: Bool {
        didSet {
            if preferences.workspacesInSeparateWindows != workspacesInSeparateWindows {
                preferences.workspacesInSeparateWindows = workspacesInSeparateWindows
            }
        }
    }

    var editingPlaybackPolicy: EditingPlaybackPolicy {
        didSet {
            if preferences.editingPlaybackPolicy != editingPlaybackPolicy {
                preferences.editingPlaybackPolicy = editingPlaybackPolicy
            }
        }
    }

    var timelineJumpInterval: TimelineJumpInterval {
        didSet {
            if preferences.timelineJumpInterval != timelineJumpInterval {
                preferences.timelineJumpInterval = timelineJumpInterval
            }
        }
    }

    var autoInputGainTargetDBFS: Double {
        didSet {
            if preferences.autoInputGainTargetDBFS != autoInputGainTargetDBFS {
                preferences.autoInputGainTargetDBFS = autoInputGainTargetDBFS
            }
        }
    }

    var autoplayAfterCut: Bool {
        didSet {
            if preferences.autoplayAfterCut != autoplayAfterCut {
                preferences.autoplayAfterCut = autoplayAfterCut
            }
        }
    }

    var cutJumpBackSeconds: Double {
        didSet {
            if preferences.cutJumpBackSeconds != cutJumpBackSeconds {
                preferences.cutJumpBackSeconds = cutJumpBackSeconds
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferences = AppPreferences(defaults: defaults)
        autosaveEnabled = preferences.autosaveEnabled
        downloadSourcesAutomatically = preferences.downloadSourcesAutomatically
        textSize = preferences.textSize
        workspacesInSeparateWindows = preferences.workspacesInSeparateWindows
        editingPlaybackPolicy = preferences.editingPlaybackPolicy
        timelineJumpInterval = preferences.timelineJumpInterval
        cutJumpBackSeconds = preferences.cutJumpBackSeconds
        autoplayAfterCut = preferences.autoplayAfterCut
        autoInputGainTargetDBFS = preferences.autoInputGainTargetDBFS
        reloadControlBar()
        reloadFillerWords()
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    private func reload() {
        reloadControlBar()
        reloadFillerWords()
        if autosaveEnabled != preferences.autosaveEnabled { autosaveEnabled = preferences.autosaveEnabled }
        if downloadSourcesAutomatically != preferences.downloadSourcesAutomatically {
            downloadSourcesAutomatically = preferences.downloadSourcesAutomatically
        }

        if textSize != preferences.textSize { textSize = preferences.textSize }
        if workspacesInSeparateWindows != preferences.workspacesInSeparateWindows {
            workspacesInSeparateWindows = preferences.workspacesInSeparateWindows
        }
        if editingPlaybackPolicy != preferences.editingPlaybackPolicy {
            editingPlaybackPolicy = preferences.editingPlaybackPolicy
        }
        if timelineJumpInterval != preferences.timelineJumpInterval {
            timelineJumpInterval = preferences.timelineJumpInterval
        }
        if cutJumpBackSeconds != preferences.cutJumpBackSeconds {
            cutJumpBackSeconds = preferences.cutJumpBackSeconds
        }
        if autoplayAfterCut != preferences.autoplayAfterCut {
            autoplayAfterCut = preferences.autoplayAfterCut
        }
        if autoInputGainTargetDBFS != preferences.autoInputGainTargetDBFS {
            autoInputGainTargetDBFS = preferences.autoInputGainTargetDBFS
        }
    }

    private func reloadFillerWords() {
        do {
            fillerWords = try preferences.fillerWords()
            fillerWordsError = nil
        } catch {
            fillerWords = nil
            fillerWordsError = "Filler-word defaults could not be loaded. Enter a valid list or Restore Defaults in Transcription Settings."
            Logger(subsystem: "com.brandonmartinez.WaveWrangler", category: "Preferences")
                .error("Invalid filler-word defaults: \(error.localizedDescription, privacy: .public)")
        }
    }

    func setFillerWords(_ value: FillerWords) {
        do {
            try preferences.setFillerWords(value)
            reloadFillerWords()
        } catch {
            fillerWordsError = "Filler entries could not be saved. Use up to 128 words or phrases, each at most 64 UTF-8 bytes."
        }
    }

    private func reloadControlBar() {
        guard let data = defaults.data(forKey: Self.controlBarKey) else {
            controlBar = .init()
            return
        }
        do {
            let value = try JSONDecoder().decode(ControlBarConfiguration.self, from: data)
            guard value.isValid else { throw CocoaError(.coderReadCorrupt) }
            if controlBar != value { controlBar = value }
            controlBarError = nil
        } catch { reportControlBarError(error) }
    }

    private func reportControlBarError(_ error: Error) {
        let message = "Control bar preferences could not be loaded or saved: \(error.localizedDescription). Restore Defaults to replace them."
        controlBarError = message
        Logger(subsystem: "com.brandonmartinez.WaveWrangler", category: "Preferences").error("\(message, privacy: .public)")
    }

    func restoreControlBar() {
        defaults.removeObject(forKey: Self.controlBarKey)
        controlBar = .init()
        controlBarError = nil
    }

    func makeTextBigger() { if let next = textSize.bigger { textSize = next } }
    func makeTextSmaller() { if let next = textSize.smaller { textSize = next } }
    func resetTextSize() { textSize = .actual }
}

// MARK: - In-app text size (CMD-20)

extension EnvironmentValues {
    @Entry var wwTextSize: TextSize = .actual
}

/// macOS text styles' base point sizes, scaled by the in-app text size.
enum WWTextStyle {
    case largeTitle, title, title2, title3, headline, body, callout, subheadline, footnote, caption

    var baseSize: Double {
        switch self {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline, .body: 13
        case .callout: 12
        case .subheadline: 11
        case .footnote, .caption: 10
        }
    }

    var weight: Font.Weight {
        switch self {
        case .headline, .title, .title2, .title3, .largeTitle: .semibold
        default: .regular
        }
    }
}

private struct ScaledFont: ViewModifier {
    @Environment(\.wwTextSize) private var textSize
    let style: WWTextStyle

    func body(content: Content) -> some View {
        content.font(.system(size: textSize.pointSize(forBase: style.baseSize), weight: style.weight))
    }
}

/// Applies the user's in-app text size to a window's root view, plus the matching control size so
/// controls stay at least the default hit size and grow with text.
private struct TextScaleRoot: ViewModifier {
    @Environment(\.wwTextSize) private var textSize

    func body(content: Content) -> some View {
        content
            .font(.system(size: textSize.pointSize(forBase: WWTextStyle.body.baseSize)))
            .controlSize(textSize.percent >= 150 ? .large : .regular)
    }
}

private struct AppEnvironmentRoot: ViewModifier {
    let settings: AppSettings

    func body(content: Content) -> some View {
        content
            .modifier(TextScaleRoot())
            .environment(\.wwTextSize, settings.textSize)
            .environment(settings)
    }
}

extension View {
    func wwFont(_ style: WWTextStyle) -> some View {
        modifier(ScaledFont(style: style))
    }

    /// Root modifier for every WaveWrangler window: text size and shared settings.
    func wwAppEnvironment(_ settings: AppSettings = .shared) -> some View {
        modifier(AppEnvironmentRoot(settings: settings))
    }
}

/// Reduce Motion: honor the system setting or the `-WWForceReduceMotion YES` test override (C05).
enum MotionPolicy {
    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || UserDefaults.standard.bool(forKey: "WWForceReduceMotion")
    }

    /// `nil` (no animation) when Reduce Motion is on.
    static func animation(_ animation: Animation = .default) -> Animation? {
        reduceMotion ? nil : animation
    }
}
