import XCTest
import SwiftData
@testable import PickleballKit

/// Two Watch-style sessions standing in for two devices on one mirrored match,
/// joined by queues so a test chooses when each message arrives.
@MainActor
final class StandaloneMatchSessionLiveTests: XCTestCase {
    @MainActor
    private final class Device {
        let session: StandaloneMatchSession
        let repository: MatchRepository
        let replicatorBox = Box()
        var events: [MatchLifecycleEvent] = []
        var finishedDismissals = 0

        final class Box { var sent: [LiveMatchState] = [] }

        init(suite: String) throws {
            repository = MatchRepository(modelContext: ModelContext(try PersistenceContainer.makeInMemoryContainer()))
            session = StandaloneMatchSession(
                repository: repository,
                pendingSync: PendingSyncStore(suiteName: suite),
                playersStore: WatchPlayersStore(suiteName: suite)
            )
            let box = replicatorBox
            session.replicator = LiveMatchReplicator(
                deviceID: UUID(), ended: EndedMatchIDStore(suiteName: suite), send: { box.sent.append($0) }
            )
            session.onLifecycleEvent = { [unowned self] in self.events.append($0) }
            session.onFinishedMatchDismissed = { [unowned self] in self.finishedDismissals += 1 }
        }

        var sent: [LiveMatchState] {
            get { replicatorBox.sent }
            set { replicatorBox.sent = newValue }
        }
    }

    private var a: Device!   // starts the match
    private var b: Device!   // follows it

    override func setUp() async throws {
        let s1 = "LiveA-\(UUID().uuidString)", s2 = "LiveB-\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: s1)?.removePersistentDomain(forName: s1)
            UserDefaults(suiteName: s2)?.removePersistentDomain(forName: s2)
        }
        a = try Device(suite: s1)
        b = try Device(suite: s2)
    }

    private let mike = SyncedPlayerRef(name: "Mike")
    private let sarah = SyncedPlayerRef(name: "Sarah")
    private let ann = SyncedPlayerRef(name: "Ann")
    private let bo = SyncedPlayerRef(name: "Bo")

    private func startOnA(format: MatchFormat = .bestOfThree, mode: PlayMode = .doubles) {
        a.session.start(
            configuration: GameConfiguration(playMode: mode), format: format, firstServingTeam: .teamA,
            players: WatchMatchPlayers(teamA: [mike, sarah], teamB: [ann, bo])
        )
    }

    private func deliver(from: Device, to: Device) {
        let messages = from.sent
        from.sent = []
        for message in messages { to.session.receiveLive(message) }
    }

    private func settle() {
        for _ in 0..<4 { deliver(from: a, to: b); deliver(from: b, to: a) }
    }

    /// A starts, B is offered and follows.
    private func startAndFollow(format: MatchFormat = .bestOfThree) {
        startOnA(format: format)
        deliver(from: a, to: b)
        b.session.acceptFollow()
    }

    private func tap(_ device: Device, _ team: Team, times count: Int = 1) {
        for _ in 0..<count {
            device.session.acknowledgeSideSwitchNotice()
            if device.session.isGameOver { device.session.startNextGame() }
            device.session.recordPoint(for: team)
            settle()
        }
    }

    // MARK: Starting and following

    func testAStartedMatchIsBroadcastWithItsIDAndPlayers() throws {
        startOnA()
        let first = try XCTUnwrap(a.sent.first)
        XCTAssertEqual(first.matchID, a.session.matchID)
        XCTAssertEqual(first.teamAPlayers, [mike, sarah])
        XCTAssertEqual(first.teamAName, "Mike & Sarah")
        XCTAssertEqual(first.phase, .live)
    }

    func testTheOtherDeviceIsOfferedTheMatchAndStaysOutUntilItAccepts() {
        startOnA()
        deliver(from: a, to: b)
        XCTAssertEqual(b.session.followOffer?.matchID, a.session.matchID)
        XCTAssertFalse(b.session.isActive)
    }

    func testAcceptingAdoptsTheMatchWithItsPlayersAndStartsTheWorkout() {
        startAndFollow()
        XCTAssertTrue(b.session.isActive)
        XCTAssertEqual(b.session.matchID, a.session.matchID)
        XCTAssertEqual(b.session.teamName(for: .teamA), "Mike & Sarah")
        XCTAssertEqual(b.events, [.started])
        XCTAssertNil(b.session.followOffer)
        XCTAssertTrue(b.sent.isEmpty, "joining sends nothing back")
    }

    func testDecliningStopsTheOfferForThatMatch() {
        startOnA()
        deliver(from: a, to: b)
        b.session.declineFollow()
        tap(a, .teamA)
        deliver(from: a, to: b)
        XCTAssertNil(b.session.followOffer)
        XCTAssertFalse(b.session.isActive)
    }

    // MARK: Scoring on either device

    func testAPointOnOneDeviceShowsOnTheOtherAndNothingEchoes() {
        startAndFollow()
        tap(a, .teamA)
        XCTAssertEqual(b.session.score(for: .teamA), 1)
        XCTAssertEqual(b.session.servingTeam, a.session.servingTeam)
        XCTAssertTrue(a.sent.isEmpty && b.sent.isEmpty)
    }

    func testPointsFromBothDevicesKeepThemInStep() {
        startAndFollow()
        tap(a, .teamA, times: 2)
        tap(b, .teamA, times: 2)
        XCTAssertEqual(a.session.score(for: .teamA), 4)
        XCTAssertEqual(b.session.score(for: .teamA), 4)
    }

    func testUndoOnOneDeviceUndoesItOnTheOther() {
        startAndFollow()
        tap(a, .teamA, times: 2)
        b.session.undo()
        settle()
        XCTAssertEqual(a.session.score(for: .teamA), 1)
        XCTAssertEqual(b.session.score(for: .teamA), 1)
    }

    func testBothDevicesScoringAtOnceConvergesAndTheLoserIsTold() {
        startAndFollow()
        a.session.recordPoint(for: .teamA)   // both score before hearing from the other
        b.session.recordPoint(for: .teamA)
        settle()

        XCTAssertEqual(a.session.score(for: .teamA), b.session.score(for: .teamA))
        XCTAssertEqual([a.session.remoteChangeNote, b.session.remoteChangeNote].compactMap { $0 }.count, 1,
                       "only the device whose change was replaced is told")
    }

    // MARK: Prompts are each device's own

    func testAGameEndingElsewhereShowsGameOverHere() {
        startAndFollow()
        var taps = 0
        while a.session.completedGameScores.isEmpty, taps < 100 {
            a.session.acknowledgeSideSwitchNotice()
            a.session.recordPoint(for: .teamA)
            settle()
            taps += 1
        }
        XCTAssertTrue(a.session.isGameOver)
        XCTAssertTrue(b.session.isGameOver, "the Watch shows its own Game Over for a game the phone ended")

        let version = b.session.replicator?.state?.version
        b.session.startNextGame()
        settle()

        XCTAssertFalse(b.session.isGameOver)
        XCTAssertFalse(a.session.isGameOver, "Next Game on one device closes Game Over on the other")
        XCTAssertEqual(a.session.replicator?.state?.version, version, "without changing the match")
    }

    func testASideSwitchReachedElsewhereRaisesTheNoticeHere() {
        startOnA(format: .bestOfOne)
        deliver(from: a, to: b)
        b.session.acceptFollow()
        tap(a, .teamA, times: 6)
        XCTAssertNotNil(a.session.sideSwitchNotice)
        XCTAssertNotNil(b.session.sideSwitchNotice)
    }

    func testDismissingSwitchSidesOnOneDeviceClosesItOnTheOther() {
        startOnA(format: .bestOfOne)
        deliver(from: a, to: b)
        b.session.acceptFollow()
        for _ in 0..<6 { a.session.recordPoint(for: .teamA); settle() }
        XCTAssertNotNil(a.session.sideSwitchNotice)
        XCTAssertNotNil(b.session.sideSwitchNotice)

        a.session.acknowledgeSideSwitchNotice()
        settle()

        XCTAssertNil(b.session.sideSwitchNotice, "OK on one device closes it on the other")
        XCTAssertEqual(a.session.score(for: .teamA), b.session.score(for: .teamA), "and changes no score")
    }

    func testNextGameOnOneDeviceClosesGameOverOnTheOther() {
        startAndFollow()
        var taps = 0
        while a.session.completedGameScores.isEmpty, taps < 100 {
            a.session.acknowledgeSideSwitchNotice()
            a.session.recordPoint(for: .teamA)
            settle()
            taps += 1
        }
        XCTAssertTrue(b.session.isGameOver)

        a.session.startNextGame()
        settle()

        XCTAssertFalse(b.session.isGameOver)
    }

    func testAPromptAlreadyDismissedElsewhereIsNotShownWhenTheStateArrivesLate() {
        startOnA(format: .bestOfOne)
        deliver(from: a, to: b)
        b.session.acceptFollow()
        for _ in 0..<6 { a.session.recordPoint(for: .teamA) }   // b hears nothing yet
        a.session.acknowledgeSideSwitchNotice()

        settle()   // the points and the dismissal arrive together

        XCTAssertNil(b.session.sideSwitchNotice)
    }

    func testASecondSwitchSidesAfterAnUndoShowsAndClosesOnBothDevices() {
        startOnA(format: .bestOfOne)
        deliver(from: a, to: b)
        b.session.acceptFollow()
        for _ in 0..<6 { a.session.recordPoint(for: .teamA); settle() }
        a.session.acknowledgeSideSwitchNotice(); settle()
        XCTAssertNil(b.session.sideSwitchNotice)

        a.session.undo(); settle()                  // back under 6: "Switch back" on both
        XCTAssertEqual(b.session.sideSwitchNotice, .switchBack)
        a.session.acknowledgeSideSwitchNotice(); settle()
        XCTAssertNil(b.session.sideSwitchNotice)

        a.session.recordPoint(for: .teamA); settle() // 6 again
        XCTAssertEqual(a.session.sideSwitchNotice, .switchSides)
        XCTAssertEqual(b.session.sideSwitchNotice, .switchSides, "shown again, not closed by the first OK")

        b.session.acknowledgeSideSwitchNotice(); settle()
        XCTAssertNil(a.session.sideSwitchNotice, "and this OK reaches the other device")
    }

    // MARK: The match ending

    func testADecidingPointScoredElsewherePausesTheWorkoutButIsNotSavedHere() throws {
        startAndFollow(format: .bestOfOne)
        var taps = 0
        while !a.session.isMatchOver, taps < 100 {
            a.session.acknowledgeSideSwitchNotice()
            a.session.recordPoint(for: .teamA)
            settle()
            taps += 1
        }
        XCTAssertTrue(b.session.isMatchOver)
        XCTAssertTrue(b.events.contains(.decided))
        XCTAssertEqual(try b.repository.fetchMatchHistory().count, 0, "saved once, by the device that finishes it")
    }

    func testUndoingTheDecidingPointElsewhereReopensTheMatchHere() throws {
        startAndFollow(format: .bestOfOne)
        var taps = 0
        while !a.session.isMatchOver, taps < 100 {
            a.session.acknowledgeSideSwitchNotice()
            a.session.recordPoint(for: .teamA)
            settle()
            taps += 1
        }
        a.session.undo()
        settle()
        XCTAssertFalse(b.session.isMatchOver)
        XCTAssertEqual(b.events.last, .reopened)
    }

    func testFinishingOnOneDeviceEndsTheOtherWithoutSavingThere() throws {
        startAndFollow(format: .bestOfOne)
        var taps = 0
        while !a.session.isMatchOver, taps < 100 {
            a.session.acknowledgeSideSwitchNotice()
            a.session.recordPoint(for: .teamA)
            settle()
            taps += 1
        }
        let id = a.session.matchID

        try a.session.dismissFinishedMatch()
        settle()

        XCTAssertFalse(b.session.isActive)
        XCTAssertEqual(b.events.last, .finished(matchID: id), "the workout is saved under the match id")
        XCTAssertEqual(try b.repository.fetchMatchHistory().count, 0)
        XCTAssertNotNil(try a.repository.fetchMatchRecord(id: id))
    }

    func testCancellingOnOneDeviceDiscardsTheOther() {
        startAndFollow()
        tap(a, .teamA)
        a.session.abandon()
        settle()
        XCTAssertFalse(b.session.isActive)
        XCTAssertEqual(b.events.last, .abandoned)
    }

    func testAMatchThatEndedIsNotOfferedAgainFromAnOldState() throws {
        startAndFollow(format: .bestOfOne)
        let early = try XCTUnwrap(a.session.replicator?.state)
        var taps = 0
        while !a.session.isMatchOver, taps < 100 {
            a.session.acknowledgeSideSwitchNotice()
            a.session.recordPoint(for: .teamA)
            settle()
            taps += 1
        }
        try a.session.dismissFinishedMatch()
        settle()

        b.session.receiveLive(early)   // the system hands over a stale cached state

        XCTAssertNil(b.session.followOffer)
        XCTAssertFalse(b.session.isActive)
    }

    func testAnOfferForAMatchThatEndsBeforeItIsFollowedIsWithdrawn() {
        startOnA()
        deliver(from: a, to: b)
        XCTAssertNotNil(b.session.followOffer)

        a.session.abandon()
        deliver(from: a, to: b)

        XCTAssertNil(b.session.followOffer)
    }

    // MARK: Relaunch

    func testAFollowerCarriesOnAfterARelaunch() throws {
        let suite = "LiveRelaunch-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let repository = MatchRepository(modelContext: ModelContext(try PersistenceContainer.makeInMemoryContainer()))
        func makeFollower() -> (StandaloneMatchSession, LiveMatchReplicator) {
            let session = StandaloneMatchSession(repository: repository, pendingSync: PendingSyncStore(suiteName: suite), playersStore: WatchPlayersStore(suiteName: suite))
            let replicator = LiveMatchReplicator(
                deviceID: UUID(), ended: EndedMatchIDStore(suiteName: suite), store: LiveMatchStateStore(suiteName: suite), send: { _ in }
            )
            session.replicator = replicator
            return (session, replicator)
        }
        startOnA()
        let (first, _) = makeFollower()
        first.receiveLive(try XCTUnwrap(a.sent.first))
        first.acceptFollow()
        first.recordPoint(for: .teamA)
        let revisionBefore = first.replicator?.state?.version.revision

        let (second, replicator) = makeFollower()
        XCTAssertTrue(second.resumeIfNeeded())

        XCTAssertEqual(second.matchID, first.matchID)
        XCTAssertEqual(replicator.state?.version.revision, revisionBefore, "the shared version survived")
    }
}
