import Foundation

/// How the Watch scoring screen arranges the two tap zones. Stacked gives each
/// zone the full width (room for names and big scores); side by side gives
/// each zone more height (a thicker target).
public enum ScoringLayout: String, CaseIterable, Sendable {
    case stacked
    case sideBySide
}

/// The "Layout" picker in the Watch's Rules sheet; the views bind to `key`
/// with `@AppStorage`. Side by side unless the player chose otherwise: the
/// thicker tap target was easier to hit in use. Someone who picked Stacked
/// keeps it (a stored choice is never overwritten by the default).
public enum ScoringLayoutPreference {
    public static let key = "watchScoringLayout"
    public static let defaultLayout = ScoringLayout.sideBySide

    public static func current(userDefaults: UserDefaults = .standard) -> ScoringLayout {
        userDefaults.string(forKey: key).flatMap(ScoringLayout.init(rawValue:)) ?? defaultLayout
    }
}
