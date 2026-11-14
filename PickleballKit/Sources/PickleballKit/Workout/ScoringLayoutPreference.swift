import Foundation

/// How the Watch scoring screen arranges the two tap zones. Stacked gives each
/// zone the full width (room for names and big scores); side by side gives
/// each zone more height (a thicker target).
public enum ScoringLayout: String, CaseIterable, Codable, Sendable {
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

    /// When the layout was last chosen on this Watch or received from the
    /// iPhone (seconds since 1970). Absent for a pick made before choices
    /// carried a time.
    public static let changedAtKey = "watchScoringLayoutChangedAt"

    /// The stored layout with the time it was chosen; `nil` when there is none
    /// (never chosen, or picked before choices carried a time).
    public static func storedChoice(userDefaults: UserDefaults = .standard) -> ScoringLayoutChoice? {
        guard let layout = userDefaults.string(forKey: key).flatMap(ScoringLayout.init(rawValue:)),
              userDefaults.object(forKey: changedAtKey) != nil else { return nil }
        return ScoringLayoutChoice(layout: layout, changedAt: Date(timeIntervalSince1970: userDefaults.double(forKey: changedAtKey)))
    }

    /// What the Watch tells the phone about its layout: the stored choice, or
    /// for a pick made before choices carried a time, the layout with the
    /// oldest possible time, so any real choice made on the phone beats it and
    /// Settings still shows what the Watch uses. `nil` when nothing was ever stored.
    public static func choiceToReport(userDefaults: UserDefaults = .standard) -> ScoringLayoutChoice? {
        if let stored = storedChoice(userDefaults: userDefaults) { return stored }
        return userDefaults.string(forKey: key).flatMap(ScoringLayout.init(rawValue:)).map {
            ScoringLayoutChoice(layout: $0, changedAt: Date(timeIntervalSince1970: 1))
        }
    }

    /// A choice made on this device (the Watch's Rules > Layout picker):
    /// stored now, and returned so it can be sent to the iPhone.
    @discardableResult
    public static func record(
        _ layout: ScoringLayout, now: Date = Date(), userDefaults: UserDefaults = .standard
    ) -> ScoringLayoutChoice {
        userDefaults.set(layout.rawValue, forKey: key)
        userDefaults.set(now.timeIntervalSince1970, forKey: changedAtKey)
        return ScoringLayoutChoice(layout: layout, changedAt: now)
    }

    /// The layout chosen on the other device, if it is newer than what is
    /// stored here. The phone repeats its choice on every launch; only a real
    /// change gets through, so a pick made here afterwards stands.
    @discardableResult
    public static func applyIncoming(_ choice: ScoringLayoutChoice?, userDefaults: UserDefaults = .standard) -> Bool {
        guard let choice, choice.isNewer(than: storedChoice(userDefaults: userDefaults)) else { return false }
        userDefaults.set(choice.layout.rawValue, forKey: key)
        userDefaults.set(choice.changedAt.timeIntervalSince1970, forKey: changedAtKey)
        return true
    }
}

/// A layout and when it was chosen. The two devices compare these, the later
/// one wins, and both end up showing the same layout.
public struct ScoringLayoutChoice: Equatable, Codable, Sendable {
    public static let layoutKey = "scoringLayout"
    public static let changedAtKey = "scoringLayoutChangedAt"

    public let layout: ScoringLayout
    public let changedAt: Date

    public init(layout: ScoringLayout, changedAt: Date) {
        self.layout = layout
        self.changedAt = changedAt
    }

    /// Property-list values, as WatchConnectivity requires.
    public var wire: [String: Any] {
        [Self.layoutKey: layout.rawValue, Self.changedAtKey: changedAt.timeIntervalSince1970]
    }

    /// `nil` unless both the layout and the time are present and readable.
    public init?(wire: [String: Any]) {
        guard let layout = (wire[Self.layoutKey] as? String).flatMap(ScoringLayout.init(rawValue:)),
              let seconds = wire[Self.changedAtKey] as? Double else { return nil }
        self.init(layout: layout, changedAt: Date(timeIntervalSince1970: seconds))
    }

    /// Whether this choice was made after `other` (`nil` counts as never).
    public func isNewer(than other: ScoringLayoutChoice?) -> Bool {
        guard let other else { return true }
        return changedAt > other.changedAt
    }
}
