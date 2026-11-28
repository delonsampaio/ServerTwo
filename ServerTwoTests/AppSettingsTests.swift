import XCTest
import PickleballKit
@testable import ServerTwo

@MainActor
final class AppSettingsTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: UUID().uuidString)!
    }

    func testTheVoiceAnnouncerIsOffForANewUser() {
        XCTAssertFalse(AppSettings(userDefaults: freshDefaults()).voiceAnnouncerEnabled)
    }

    func testTurningTheVoiceAnnouncerOnIsRemembered() {
        let defaults = freshDefaults()
        AppSettings(userDefaults: defaults).voiceAnnouncerEnabled = true
        XCTAssertTrue(AppSettings(userDefaults: defaults).voiceAnnouncerEnabled)
    }

    func testHapticsStillDefaultToOn() {
        XCTAssertTrue(AppSettings(userDefaults: freshDefaults()).hapticsEnabled)
    }

    func testTheLiveActivityDefaultsToOn() {
        XCTAssertTrue(AppSettings(userDefaults: freshDefaults()).liveActivityEnabled)
    }

    func testTheLiveActivitySettingIsRemembered() {
        let defaults = freshDefaults()
        AppSettings(userDefaults: defaults).liveActivityEnabled = false
        XCTAssertFalse(AppSettings(userDefaults: defaults).liveActivityEnabled)
        AppSettings(userDefaults: defaults).liveActivityEnabled = true
        XCTAssertTrue(AppSettings(userDefaults: defaults).liveActivityEnabled)
    }

    func testTheWatchLayoutHasNoPhoneChoiceUntilOneIsMade() {
        // Nothing is sent to the Watch, so a layout picked there is not overridden.
        XCTAssertNil(AppSettings(userDefaults: freshDefaults()).watchScoringLayout)
    }

    func testTheWatchLayoutChoiceIsRemembered() {
        let defaults = freshDefaults()
        AppSettings(userDefaults: defaults).watchScoringLayout = .stacked
        XCTAssertEqual(AppSettings(userDefaults: defaults).watchScoringLayout, .stacked)
        AppSettings(userDefaults: defaults).watchScoringLayout = .sideBySide
        XCTAssertEqual(AppSettings(userDefaults: defaults).watchScoringLayout, .sideBySide)
    }

    func testClearingTheWatchLayoutChoiceRemovesIt() {
        let defaults = freshDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.watchScoringLayout = .stacked
        settings.watchScoringLayout = nil
        XCTAssertNil(AppSettings(userDefaults: defaults).watchScoringLayout)
    }

    func testAChoiceFromTheWatchIsAppliedWhenNewerAndRemembered() throws {
        let defaults = freshDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.watchScoringLayout = .sideBySide
        let later = ScoringLayoutChoice(layout: .stacked, changedAt: Date().addingTimeInterval(60))

        XCTAssertTrue(settings.applyWatchChoice(later))

        XCTAssertEqual(settings.watchScoringLayout, .stacked)
        let remembered = try XCTUnwrap(AppSettings(userDefaults: defaults).watchLayoutChoice)
        XCTAssertEqual(remembered.layout, later.layout)
        // Saved as seconds and read back, so compare the time with a tolerance.
        XCTAssertEqual(remembered.changedAt.timeIntervalSince1970, later.changedAt.timeIntervalSince1970, accuracy: 0.001)
    }

    func testAnOlderChoiceFromTheWatchIsIgnored() {
        let settings = AppSettings(userDefaults: freshDefaults())
        settings.watchScoringLayout = .sideBySide
        let earlier = ScoringLayoutChoice(layout: .stacked, changedAt: Date().addingTimeInterval(-60))

        XCTAssertFalse(settings.applyWatchChoice(earlier))

        XCTAssertEqual(settings.watchScoringLayout, .sideBySide)
    }

    func testTheWatchReportingItsLayoutFillsAnEmptyChoice() {
        let settings = AppSettings(userDefaults: freshDefaults())
        let fromWatch = ScoringLayoutChoice(layout: .stacked, changedAt: Date(timeIntervalSince1970: 1))

        XCTAssertTrue(settings.applyWatchChoice(fromWatch))

        XCTAssertEqual(settings.watchScoringLayout, .stacked, "Settings shows what the Watch already uses")
    }

    func testFollowingWatchMatchesAutomaticallyIsOnByDefaultAndRemembered() {
        let defaults = freshDefaults()
        XCTAssertTrue(AppSettings(userDefaults: defaults).followsWatchMatchesAutomatically)
        AppSettings(userDefaults: defaults).followsWatchMatchesAutomatically = false
        XCTAssertFalse(AppSettings(userDefaults: defaults).followsWatchMatchesAutomatically)
    }
}
