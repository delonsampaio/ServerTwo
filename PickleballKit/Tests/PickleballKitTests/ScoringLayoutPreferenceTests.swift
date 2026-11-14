import XCTest
@testable import PickleballKit

final class ScoringLayoutPreferenceTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "ScoringLayoutPreferenceTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    func testDefaultsToSideBySide() {
        XCTAssertEqual(ScoringLayoutPreference.current(userDefaults: makeDefaults()), .sideBySide)
        XCTAssertEqual(ScoringLayoutPreference.defaultLayout, .sideBySide)
    }

    func testStackedStaysWhenSomeoneChoseIt() {
        let defaults = makeDefaults()
        defaults.set(ScoringLayout.stacked.rawValue, forKey: ScoringLayoutPreference.key)
        XCTAssertEqual(ScoringLayoutPreference.current(userDefaults: defaults), .stacked)
    }

    func testAnUnknownStoredValueFallsBackToTheDefault() {
        let defaults = makeDefaults()
        defaults.set("diagonal", forKey: ScoringLayoutPreference.key)
        XCTAssertEqual(ScoringLayoutPreference.current(userDefaults: defaults), ScoringLayoutPreference.defaultLayout)
    }
}
