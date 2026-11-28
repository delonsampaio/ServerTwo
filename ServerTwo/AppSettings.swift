import SwiftUI
import Observation
import PickleballKit

enum ColorSchemePreference: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Backs its properties with `UserDefaults` manually (via `didSet`) rather
/// than `@AppStorage`, because `@AppStorage` and `@Observable` don't compose
/// on the same stored property — see this plan's Global Constraints.
@Observable
final class AppSettings {
    private enum Keys {
        static let voiceAnnouncerEnabled = "voiceAnnouncerEnabled"
        static let hapticsEnabled = "hapticsEnabled"
        static let liveActivityEnabled = "liveActivityEnabled"
        static let theme = "theme"
        static let watchScoringLayout = "watchScoringLayoutFromSettings"
        static let watchScoringLayoutChangedAt = "watchScoringLayoutChangedAt"
        static let followsWatchMatchesAutomatically = "followsWatchMatchesAutomatically"
    }

    private let userDefaults: UserDefaults

    var voiceAnnouncerEnabled: Bool {
        didSet { userDefaults.set(voiceAnnouncerEnabled, forKey: Keys.voiceAnnouncerEnabled) }
    }

    var hapticsEnabled: Bool {
        didSet { userDefaults.set(hapticsEnabled, forKey: Keys.hapticsEnabled) }
    }

    var liveActivityEnabled: Bool {
        didSet { userDefaults.set(liveActivityEnabled, forKey: Keys.liveActivityEnabled) }
    }

    var theme: ColorSchemePreference {
        didSet { userDefaults.set(theme.rawValue, forKey: Keys.theme) }
    }

    /// A match started on the Watch is followed here without asking (unless a
    /// match is under way on the phone). On by default.
    var followsWatchMatchesAutomatically: Bool {
        didSet { userDefaults.set(followsWatchMatchesAutomatically, forKey: Keys.followsWatchMatchesAutomatically) }
    }

    /// The Watch's scoring layout with when it was chosen, on this phone or on
    /// the Watch; the later choice wins on both. `nil` until someone chooses:
    /// nothing is sent, so a layout picked on the Watch before then is left alone.
    private(set) var watchLayoutChoice: ScoringLayoutChoice? {
        didSet {
            if let watchLayoutChoice {
                userDefaults.set(watchLayoutChoice.layout.rawValue, forKey: Keys.watchScoringLayout)
                userDefaults.set(watchLayoutChoice.changedAt.timeIntervalSince1970, forKey: Keys.watchScoringLayoutChangedAt)
            } else {
                userDefaults.removeObject(forKey: Keys.watchScoringLayout)
                userDefaults.removeObject(forKey: Keys.watchScoringLayoutChangedAt)
            }
        }
    }

    /// What Settings shows and sets. Choosing stamps the time, so the choice
    /// reaches the Watch as the newest one.
    var watchScoringLayout: ScoringLayout? {
        get { watchLayoutChoice?.layout }
        set { watchLayoutChoice = newValue.map { ScoringLayoutChoice(layout: $0, changedAt: Date()) } }
    }

    /// A choice made on the Watch. Applied only if it is newer than the one
    /// here (the Watch also reports its layout when it connects).
    @discardableResult
    func applyWatchChoice(_ choice: ScoringLayoutChoice) -> Bool {
        guard choice.isNewer(than: watchLayoutChoice) else { return false }
        watchLayoutChoice = choice
        return true
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        // Off until the user turns it on: it speaks through the silent switch
        // and ducks other audio, which should be a deliberate choice.
        // (`bool(forKey:)` is false when the key was never set.)
        self.voiceAnnouncerEnabled = userDefaults.bool(forKey: Keys.voiceAnnouncerEnabled)
        self.hapticsEnabled = userDefaults.object(forKey: Keys.hapticsEnabled) == nil
            ? true
            : userDefaults.bool(forKey: Keys.hapticsEnabled)
        // On for everyone, including existing users who never saw the switch:
        // the Live Activity was already on before there was a setting.
        self.liveActivityEnabled = userDefaults.object(forKey: Keys.liveActivityEnabled) == nil
            ? true
            : userDefaults.bool(forKey: Keys.liveActivityEnabled)
        self.theme = ColorSchemePreference(rawValue: userDefaults.string(forKey: Keys.theme) ?? "") ?? .system
        self.followsWatchMatchesAutomatically = userDefaults.object(forKey: Keys.followsWatchMatchesAutomatically) == nil
            ? true
            : userDefaults.bool(forKey: Keys.followsWatchMatchesAutomatically)
        self.watchLayoutChoice = userDefaults.string(forKey: Keys.watchScoringLayout)
            .flatMap(ScoringLayout.init(rawValue:))
            .map { layout in
                // A value saved before choices carried a time counts as the oldest.
                ScoringLayoutChoice(
                    layout: layout,
                    changedAt: Date(timeIntervalSince1970: userDefaults.double(forKey: Keys.watchScoringLayoutChangedAt))
                )
            }
    }
}
