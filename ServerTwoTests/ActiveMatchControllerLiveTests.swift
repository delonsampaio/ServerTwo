import XCTest
import SwiftData
@testable import ServerTwo
import PickleballKit

/// The phone's controller and a Watch session standing in for the two devices
/// of one mirrored match, joined by queues so a test chooses when each
/// message arrives.
@MainActor
final class ActiveMatchControllerLiveTests: XCTestCase {
    private final class Outbox { var items: [LiveMatchState] = [] }

    private var container: ModelContainer!
    private var defaults: UserDefaults!
    private var phone: ActiveMatchController!
    private var phoneOut = Outbox()
    private var watch: StandaloneMatchSession!
    private var watchRepository: MatchRepository!
    private var watchOut = Outbox()
    private var watchEvents: [MatchLifecycleEvent] = []
    private var suiteNames: [String] = []

    override func setUp() async throws {
        container = try PersistenceContainer.makeInMemoryContainer()
        let suite = "LiveController-\(UUID().uuidString)"
        suiteNames = [suite]
        defaults = UserDefaults(suiteName: suite)!
        phone = makePhone()

        let watchSuite = "LiveWatch-\(UUID().uuidString)"
        suiteNames.append(watchSuite)
        watchRepository = MatchRepository(modelContext: ModelContext(try PersistenceContainer.makeInMemoryContainer()))
        watch = StandaloneMatchSession(
            repository: watchRepository,
            pendingSync: PendingSyncStore(suiteName: watchSuite),
            playersStore: WatchPlayersStore(suiteName: watchSuite)
        )
        let out = watchOut
        watch.replicator = LiveMatchReplicator(
            deviceID: UUID(), ended: EndedMatchIDStore(suiteName: watchSuite), send: { out.items.append($0) }
        )
        watch.onLifecycleEvent = { [unowned self] in watchEvents.append($0) }
    }

    override func tearDown() async throws {
        for suite in suiteNames { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    private func makePhone(store: LiveMatchStateStore? = nil) -> ActiveMatchController {
        let controller = ActiveMatchController(modelContext: ModelContext(container), userDefaults: defaults)
        let out = phoneOut
        controller.replicator = LiveMatchReplicator(
            deviceID: UUID(), ended: EndedMatchIDStore(suiteName: suiteNames[0]), store: store, send: { out.items.append($0) }
        )
        return controller
    }

    private func phoneRepository() -> MatchRepository {
        MatchRepository(modelContext: ModelContext(container))
    }

    private func startOnPhone(format: MatchFormat = .bestOfThree) throws {
        let repository = phoneRepository()
        let mike = try XCTUnwrap(try repository.upsertSavedPlayer(name: "Mike"))
        let sarah = try XCTUnwrap(try repository.upsertSavedPlayer(name: "Sarah"))
        phone.stageMatch(PendingMatchSetup(
            configuration: GameConfiguration(), matchFormat: format, teamAName: "", teamBName: "",
            teamAPlayerIDs: [mike.id, sarah.id], teamBPlayerIDs: []
        ))
        phone.confirmFirstServe(.teamA)
    }

    private func startOnWatch(format: MatchFormat = .bestOfThree) {
        watch.start(
            configuration: GameConfiguration(), format: format, firstServingTeam: .teamA,
            players: WatchMatchPlayers(
                teamA: [SyncedPlayerRef(name: "Zed"), SyncedPlayerRef(name: "Mike")],
                teamB: [SyncedPlayerRef(name: "Ann"), SyncedPlayerRef(name: "Bo")]
            )
        )
    }

    private func toWatch() { let m = phoneOut.items; phoneOut.items = []; m.forEach { watch.receiveLive($0) } }
    private func toPhone() { let m = watchOut.items; watchOut.items = []; m.forEach { phone.receiveLive($0) } }
    private func settle() { for _ in 0..<4 { toWatch(); toPhone() } }

    private func playMatchOut(on score: () -> Void, until over: () -> Bool) {
        var taps = 0
        while !over(), taps < 400 { score(); taps += 1 }
    }

    // MARK: Starting and following

    func testAMatchStartedOnThePhoneIsBroadcastWithItsPlayerReferences() throws {
        try startOnPhone()
        let first = try XCTUnwrap(phoneOut.items.first)
        XCTAssertEqual(first.matchID, phone.activeMatchID)
        XCTAssertEqual(first.teamAPlayers.map(\.name), ["Mike", "Sarah"])
        XCTAssertTrue(first.teamAPlayers.allSatisfy { $0.savedPlayerID != nil })
    }

    func testTheWatchFollowsAPhoneMatchAndPointsGoBothWays() throws {
        try startOnPhone()
        toWatch()
        watch.acceptFollow()
        XCTAssertEqual(watch.matchID, phone.activeMatchID)
        XCTAssertEqual(watch.teamName(for: .teamA), "Mike & Sarah")

        phone.recordPoint(for: .teamA); settle()
        XCTAssertEqual(watch.score(for: .teamA), 1)
        watch.recordPoint(for: .teamA); settle()
        XCTAssertEqual(phone.match?.currentGame.state.teamAScore, 2)
    }

    func testAReceivedStateChangesThePhoneMatchInPlace() throws {
        try startOnPhone()
        toWatch(); watch.acceptFollow()
        let before = try XCTUnwrap(phone.match).self
        let identity = ObjectIdentifier(before)

        watch.recordPoint(for: .teamA); settle()

        XCTAssertEqual(phone.match.map(ObjectIdentifier.init), identity, "ScoringView resets its prompts if the object changes")
        XCTAssertEqual(before.currentGame.state.teamAScore, 1)
    }

    func testAPointFromTheWatchDoesNotBuzzThePhoneButOneTappedHereDoes() throws {
        try startOnPhone()
        toWatch(); watch.acceptFollow()

        watch.recordPoint(for: .teamA); settle()
        XCTAssertTrue(phone.lastChangeWasRemote)

        phone.recordPoint(for: .teamA)
        XCTAssertFalse(phone.lastChangeWasRemote)
    }

    func testDecliningStopsOfferingThatMatch() throws {
        startOnWatch()
        toPhone()
        XCTAssertNotNil(phone.followOffer)
        phone.declineFollow()
        watch.recordPoint(for: .teamA); toPhone()
        XCTAssertNil(phone.followOffer)
        XCTAssertNil(phone.match)
    }

    // MARK: Following a Watch match

    func testAWatchMatchIsOfferedAndJoinedWithItsPlayers() throws {
        startOnWatch()
        toPhone()
        XCTAssertEqual(phone.followOffer?.matchID, watch.matchID)
        XCTAssertNil(phone.match, "nothing joins by itself")

        phone.acceptFollow()

        XCTAssertEqual(phone.activeMatchID, watch.matchID)
        XCTAssertEqual(phone.teamAName, "Zed & Mike")
        XCTAssertNil(phone.followOffer)
    }

    func testFinishingAFollowedMatchSavesTheNamesTypedOnTheWatchAsPlayers() throws {
        startOnWatch(format: .bestOfOne)
        toPhone(); phone.acceptFollow()
        playMatchOut(on: { phone.recordPoint(for: .teamA); settle() }, until: { phone.match?.isMatchOver ?? true })

        let record = try phone.finishMatch()

        let names = Set(try phoneRepository().fetchAllSavedPlayers().map(\.name))
        XCTAssertTrue(names.isSuperset(of: ["Zed", "Mike", "Ann", "Bo"]), "\(names)")
        XCTAssertEqual(record.id, watch.matchID)
        let sides = record.teamSides ?? []
        XCTAssertEqual(sides.map { $0.players?.count ?? 0 }.reduce(0, +), 4)
    }

    func testTheWatchFinishingEndsThePhoneCopyWithoutSavingItThere() throws {
        startOnWatch(format: .bestOfOne)
        toPhone(); phone.acceptFollow()
        playMatchOut(on: { watch.acknowledgeSideSwitchNotice(); watch.recordPoint(for: .teamA); settle() }, until: { watch.isMatchOver })

        try watch.dismissFinishedMatch()
        settle()

        XCTAssertNil(phone.match)
        XCTAssertEqual(try phoneRepository().fetchMatchHistory().count, 0, "saved once, by the device that finished it")
    }

    func testTheWatchCancellingEndsThePhoneCopy() throws {
        startOnWatch()
        toPhone(); phone.acceptFollow()
        watch.abandon(); settle()
        XCTAssertNil(phone.match)
        XCTAssertEqual(try phoneRepository().fetchMatchHistory().count, 0)
    }

    // MARK: A match started here

    func testFinishingOnThePhoneEndsTheWatchCopy() throws {
        try startOnPhone(format: .bestOfOne)
        toWatch(); watch.acceptFollow()
        playMatchOut(on: { phone.recordPoint(for: .teamA); settle() }, until: { phone.match?.isMatchOver ?? true })
        let id = try XCTUnwrap(phone.activeMatchID)

        try phone.finishMatch()
        settle()

        XCTAssertFalse(watch.isActive)
        XCTAssertEqual(watchEvents.last, .finished(matchID: id))
        XCTAssertEqual(try watchRepository.fetchMatchHistory().count, 0)
    }

    func testCancellingOnThePhoneDiscardsTheWatchCopy() throws {
        try startOnPhone()
        toWatch(); watch.acceptFollow()
        phone.cancelActiveMatch(); settle()
        XCTAssertFalse(watch.isActive)
        XCTAssertEqual(watchEvents.last, .abandoned)
    }

    func testFollowingAnotherMatchEndsTheOneUnderWay() throws {
        try startOnPhone()
        startOnWatch()
        toPhone()   // the phone is offered the Watch's match while in its own
        let mine = phone.activeMatchID

        phone.acceptFollow()

        XCTAssertEqual(phone.activeMatchID, watch.matchID)
        XCTAssertNotEqual(phone.activeMatchID, mine)
    }

    // MARK: Ended and cancelled edge cases

    func testAnOfferForAMatchThatEndsBeforeItIsFollowedIsWithdrawn() throws {
        startOnWatch(format: .bestOfOne)
        toPhone()
        XCTAssertNotNil(phone.followOffer)

        watch.abandon()
        toPhone()

        XCTAssertNil(phone.followOffer, "the Watch cancelled it; nothing left to follow")
    }

    func testTheCachedContextOfAFinishedMatchNeverOffersItAgain() throws {
        startOnWatch(format: .bestOfOne)
        let early = try XCTUnwrap(watchOut.items.first)
        toPhone(); phone.acceptFollow()
        watch.abandon(); settle()
        XCTAssertNil(phone.match)

        phone.receiveLive(early)   // the system hands the phone the Watch's old context again

        XCTAssertNil(phone.followOffer)
        XCTAssertNil(phone.match)
    }

    func testTheStateTheWatchReadsAfterTheMatchEndedHasNoLiveMatch() throws {
        try startOnPhone()
        toWatch(); watch.acceptFollow()
        phone.cancelActiveMatch()
        XCTAssertNil(phone.replicator?.state, "so the context pushed to the Watch no longer carries the match")
    }

    // MARK: Prompts dismissed on either device

    func testSwitchSidesDismissedOnThePhoneClosesOnTheWatch() throws {
        try startOnPhone(format: .bestOfOne)
        toWatch(); watch.acceptFollow()
        for _ in 0..<6 { phone.recordPoint(for: .teamA); settle() }
        XCTAssertNotNil(watch.sideSwitchNotice)

        phone.acknowledgePrompt(.sideSwitch(gameIndex: 0, direction: .switchSides))
        settle()

        XCTAssertNil(watch.sideSwitchNotice)
    }

    func testSwitchSidesDismissedOnTheWatchReachesThePhone() throws {
        try startOnPhone(format: .bestOfOne)
        toWatch(); watch.acceptFollow()
        for _ in 0..<6 { phone.recordPoint(for: .teamA); settle() }

        watch.acknowledgeSideSwitchNotice()
        settle()

        XCTAssertTrue(phone.isAcknowledged(.sideSwitch(gameIndex: 0, direction: .switchSides)),
                      "the scoring screen closes its sheet when it sees this")
    }

    func testASecondSwitchSidesAfterAnUndoIsNotTakenAsAlreadyDismissed() throws {
        try startOnPhone(format: .bestOfOne)
        toWatch(); watch.acceptFollow()
        let crossing = LivePrompt.sideSwitch(gameIndex: 0, direction: .switchSides)
        for _ in 0..<6 { phone.recordPoint(for: .teamA); settle() }
        watch.acknowledgeSideSwitchNotice(); settle()
        XCTAssertTrue(phone.isAcknowledged(crossing))

        phone.undo(); settle()
        watch.acknowledgeSideSwitchNotice(); settle()   // "Switch back"
        phone.recordPoint(for: .teamA); settle()         // 6 again

        XCTAssertFalse(phone.isAcknowledged(crossing), "the phone shows this one")
        XCTAssertNotNil(watch.sideSwitchNotice)
        phone.acknowledgePrompt(crossing); settle()
        XCTAssertNil(watch.sideSwitchNotice, "and its OK closes the Watch's")
    }

    func testAPromptKeyMatchesTheWatchsKeyForTheSamePrompt() {
        let sideSwitch = ScoringPrompt.sideSwitch(
            gameIndex: 2, direction: .switchBack, threshold: 6,
            teamAName: "A", teamBName: "B", teamAScore: 5, teamBScore: 3
        )
        XCTAssertEqual(sideSwitch.livePrompt, .sideSwitch(gameIndex: 2, direction: .switchBack))
        let gameOver = ScoringPrompt.gameOver(
            gameNumber: 1, teamAName: "A", teamBName: "B", teamAScore: 11, teamBScore: 4,
            winner: .teamA, teamAGames: 1, teamBGames: 0, firstServerName: "B"
        )
        XCTAssertEqual(gameOver.livePrompt, .gameOver(gameNumber: 1))
        let cancel = ScoringPrompt.cancelMatch(teamAName: "A", teamBName: "B", teamAScore: 0, teamBScore: 0, teamAGames: 0, teamBGames: 0, completedGameCount: 0)
        XCTAssertNil(cancel.livePrompt, "Cancel Match is this device's own question")
    }

    // MARK: Following automatically, and the notification

    private var announcements: [(LiveMatchState, Bool)] = []

    private func recordAnnouncements() {
        phone.onWatchMatchAnnounced = { [unowned self] state, followed in announcements.append((state, followed)) }
    }

    func testWithAutomaticFollowingOnAWatchMatchIsJoinedAndAnnouncedOnce() {
        phone.followsWatchMatchesAutomatically = { true }
        recordAnnouncements()
        startOnWatch()

        toPhone()
        watch.recordPoint(for: .teamA); toPhone()

        XCTAssertEqual(phone.activeMatchID, watch.matchID, "joined without a tap")
        XCTAssertNil(phone.followOffer)
        XCTAssertEqual(announcements.count, 1, "one notification per match, not one per point")
        XCTAssertEqual(announcements.first?.1, true)
    }

    func testWithAutomaticFollowingOffTheMatchIsOfferedAndAnnouncedOnce() {
        phone.followsWatchMatchesAutomatically = { false }
        recordAnnouncements()
        startOnWatch()

        toPhone()
        watch.recordPoint(for: .teamA); toPhone()

        XCTAssertNil(phone.match)
        XCTAssertNotNil(phone.followOffer)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements.first?.1, false, "asks: Follow or Not now")
    }

    func testAMatchUnderWayOnThePhoneIsNeverReplacedAutomatically() throws {
        phone.followsWatchMatchesAutomatically = { true }
        recordAnnouncements()
        try startOnPhone()
        let mine = phone.activeMatchID
        startOnWatch()

        toPhone()

        XCTAssertEqual(phone.activeMatchID, mine)
        XCTAssertNotNil(phone.followOffer, "offered instead")
        XCTAssertEqual(announcements.first?.1, false)
    }

    func testFollowFromTheNotificationJoinsEvenIfTheOfferArrivesAfterARelaunch() {
        startOnWatch()
        let id = watch.matchID

        phone.requestFollow(matchID: id)   // tapped before this launch heard of the match
        XCTAssertNil(phone.match)
        toPhone()                           // the Watch's state arrives

        XCTAssertEqual(phone.activeMatchID, id)
    }

    func testNotNowFromTheNotificationDeclinesThatMatch() {
        startOnWatch()
        toPhone()
        phone.declineFollow(matchID: watch.matchID)
        watch.recordPoint(for: .teamA); toPhone()
        XCTAssertNil(phone.followOffer)
        XCTAssertNil(phone.match)
    }

    // MARK: Conflicts and relaunch

    func testBothDevicesScoringAtOnceConvergesAndOnlyTheLoserIsTold() throws {
        try startOnPhone()
        toWatch(); watch.acceptFollow()

        phone.recordPoint(for: .teamA)
        watch.recordPoint(for: .teamA)
        settle()

        XCTAssertEqual(phone.match?.currentGame.state.teamAScore, watch.score(for: .teamA))
        XCTAssertEqual([phone.remoteChangeNote, watch.remoteChangeNote].compactMap { $0 }.count, 1)
    }

    func testAFollowingPhoneCarriesOnAfterARelaunch() throws {
        let suite = "LiveRelaunch-\(UUID().uuidString)"
        suiteNames.append(suite)
        phone = makePhone(store: LiveMatchStateStore(suiteName: suite))
        startOnWatch()
        toPhone(); phone.acceptFollow()
        watch.recordPoint(for: .teamA); settle()
        let revision = phone.replicator?.state?.version.revision

        let relaunched = makePhone(store: LiveMatchStateStore(suiteName: suite))
        relaunched.resumeIfNeeded()

        XCTAssertEqual(relaunched.activeMatchID, watch.matchID)
        XCTAssertEqual(relaunched.replicator?.state?.version.revision, revision)
    }
}
