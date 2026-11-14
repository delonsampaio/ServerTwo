import XCTest
import os
@testable import PickleballKit

/// The scoring layout can be chosen on the iPhone (Settings) or on the Watch
/// (Rules > Layout). Each choice carries the time it was made, and the later
/// one wins on both devices; the phone says nothing until someone has chosen.
@MainActor
final class ScoringLayoutSyncTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let t1 = Date(timeIntervalSince1970: 2_000)
    private let t2 = Date(timeIntervalSince1970: 3_000)

    private func makeDefaults() -> UserDefaults {
        let suite = "ScoringLayoutSyncTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    // MARK: Wire format

    func testAChoiceRoundTripsThroughItsWireForm() {
        let choice = ScoringLayoutChoice(layout: .stacked, changedAt: t1)
        XCTAssertEqual(ScoringLayoutChoice(wire: choice.wire), choice)
    }

    func testAnUnreadableChoiceIsNil() {
        XCTAssertNil(ScoringLayoutChoice(wire: [:]))
        XCTAssertNil(ScoringLayoutChoice(wire: [ScoringLayoutChoice.layoutKey: "diagonal", ScoringLayoutChoice.changedAtKey: 5.0]))
        XCTAssertNil(ScoringLayoutChoice(wire: [ScoringLayoutChoice.layoutKey: "stacked"]), "no time, no way to order it")
    }

    func testTheChoiceTravelsInThePhoneState() {
        let choice = ScoringLayoutChoice(layout: .stacked, changedAt: t1)
        let context = PhoneStateContext(proUnlocked: true, completedMatchCount: 2, scoringLayout: choice)
        XCTAssertEqual(PhoneStateContext(applicationContext: context.applicationContext), context)
    }

    func testPhoneStateWithoutAChoiceReadsAsNoOpinion() {
        let context = PhoneStateContext(proUnlocked: false, completedMatchCount: 0)
        XCTAssertNil(context.applicationContext[ScoringLayoutChoice.layoutKey])
        XCTAssertNil(PhoneStateContext(applicationContext: context.applicationContext)?.scoringLayout)
    }

    func testAnUnreadableChoiceDoesNotSpoilTheRestOfThePhoneState() {
        var raw = PhoneStateContext(proUnlocked: true, completedMatchCount: 3).applicationContext
        raw[ScoringLayoutChoice.layoutKey] = "diagonal"
        raw[ScoringLayoutChoice.changedAtKey] = 9.0
        let context = PhoneStateContext(applicationContext: raw)
        XCTAssertEqual(context?.completedMatchCount, 3)
        XCTAssertNil(context?.scoringLayout)
    }

    // MARK: Ordering

    func testTheLaterChoiceWins() {
        let older = ScoringLayoutChoice(layout: .stacked, changedAt: t0)
        let newer = ScoringLayoutChoice(layout: .sideBySide, changedAt: t1)
        XCTAssertTrue(newer.isNewer(than: older))
        XCTAssertFalse(older.isNewer(than: newer))
        XCTAssertFalse(newer.isNewer(than: newer), "the same choice again changes nothing")
        XCTAssertTrue(newer.isNewer(than: nil))
    }

    // MARK: Publisher

    private final class FakePusher: PhoneStatePushing {
        private let lock = OSAllocatedUnfairLock<[PhoneStateContext]>(initialState: [])
        func push(_ context: PhoneStateContext) { lock.withLock { $0.append(context) } }
        var contexts: [PhoneStateContext] { lock.withLock { $0 } }
    }

    func testThePublisherSendsTheCurrentChoiceEachTime() {
        var choice: ScoringLayoutChoice?
        let pusher = FakePusher()
        let publisher = PhoneStatePublisher(
            pusher: pusher, isPro: { false }, completedMatchCount: { 0 }, scoringLayout: { choice }
        )

        publisher.publish()
        choice = ScoringLayoutChoice(layout: .stacked, changedAt: t1)
        publisher.publish()

        XCTAssertEqual(pusher.contexts.map(\.scoringLayout), [nil, ScoringLayoutChoice(layout: .stacked, changedAt: t1)])
    }

    // MARK: The Watch's own copy

    func testAChoiceMadeOnTheWatchIsRememberedWithItsTime() {
        let defaults = makeDefaults()

        let choice = ScoringLayoutPreference.record(.stacked, now: t1, userDefaults: defaults)

        XCTAssertEqual(choice, ScoringLayoutChoice(layout: .stacked, changedAt: t1))
        XCTAssertEqual(ScoringLayoutPreference.current(userDefaults: defaults), .stacked)
        XCTAssertEqual(ScoringLayoutPreference.storedChoice(userDefaults: defaults), choice)
    }

    func testAPickFromBeforeTimestampsHasNoStoredChoice() {
        let defaults = makeDefaults()
        defaults.set(ScoringLayout.stacked.rawValue, forKey: ScoringLayoutPreference.key)
        XCTAssertNil(ScoringLayoutPreference.storedChoice(userDefaults: defaults))
    }

    func testANewerPhoneChoiceIsApplied() {
        let defaults = makeDefaults()
        _ = ScoringLayoutPreference.record(.sideBySide, now: t0, userDefaults: defaults)

        let applied = ScoringLayoutPreference.applyIncoming(
            ScoringLayoutChoice(layout: .stacked, changedAt: t1), userDefaults: defaults
        )

        XCTAssertTrue(applied)
        XCTAssertEqual(ScoringLayoutPreference.current(userDefaults: defaults), .stacked)
    }

    func testAnOlderPhoneChoiceDoesNotOverrideALaterWatchPick() {
        let defaults = makeDefaults()
        _ = ScoringLayoutPreference.record(.sideBySide, now: t2, userDefaults: defaults)

        let applied = ScoringLayoutPreference.applyIncoming(
            ScoringLayoutChoice(layout: .stacked, changedAt: t1), userDefaults: defaults
        )

        XCTAssertFalse(applied)
        XCTAssertEqual(ScoringLayoutPreference.current(userDefaults: defaults), .sideBySide)
    }

    func testThePhoneRepeatingItsChoiceOnEveryLaunchChangesNothing() {
        let defaults = makeDefaults()
        let fromPhone = ScoringLayoutChoice(layout: .stacked, changedAt: t1)
        XCTAssertTrue(ScoringLayoutPreference.applyIncoming(fromPhone, userDefaults: defaults))
        _ = ScoringLayoutPreference.record(.sideBySide, now: t2, userDefaults: defaults)

        XCTAssertFalse(ScoringLayoutPreference.applyIncoming(fromPhone, userDefaults: defaults))
        XCTAssertEqual(ScoringLayoutPreference.current(userDefaults: defaults), .sideBySide)
    }

    func testNoPhoneChoiceLeavesTheWatchAlone() {
        let defaults = makeDefaults()
        defaults.set(ScoringLayout.stacked.rawValue, forKey: ScoringLayoutPreference.key)

        XCTAssertFalse(ScoringLayoutPreference.applyIncoming(nil, userDefaults: defaults))
        XCTAssertEqual(ScoringLayoutPreference.current(userDefaults: defaults), .stacked)
    }

    func testAPhoneChoiceBeatsAnOldWatchPickThatHadNoTime() {
        let defaults = makeDefaults()
        defaults.set(ScoringLayout.stacked.rawValue, forKey: ScoringLayoutPreference.key)

        XCTAssertTrue(ScoringLayoutPreference.applyIncoming(
            ScoringLayoutChoice(layout: .sideBySide, changedAt: t0), userDefaults: defaults
        ))
        XCTAssertEqual(ScoringLayoutPreference.current(userDefaults: defaults), .sideBySide)
    }

    // MARK: What the Watch tells the phone

    func testTheWatchReportsNothingBeforeAnyLayoutWasEverStored() {
        XCTAssertNil(ScoringLayoutPreference.choiceToReport(userDefaults: makeDefaults()))
    }

    func testTheWatchReportsItsTimedChoice() {
        let defaults = makeDefaults()
        let choice = ScoringLayoutPreference.record(.stacked, now: t1, userDefaults: defaults)
        XCTAssertEqual(ScoringLayoutPreference.choiceToReport(userDefaults: defaults), choice)
    }

    func testAnOldWatchPickIsReportedAsTheOldestChoiceSoAnyPhoneChoiceBeatsIt() {
        let defaults = makeDefaults()
        defaults.set(ScoringLayout.stacked.rawValue, forKey: ScoringLayoutPreference.key)

        let reported = ScoringLayoutPreference.choiceToReport(userDefaults: defaults)

        XCTAssertEqual(reported?.layout, .stacked)
        XCTAssertTrue(ScoringLayoutChoice(layout: .sideBySide, changedAt: t0).isNewer(than: reported))
    }
}
