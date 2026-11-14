import XCTest
@testable import PickleballKit

/// The state two devices replicate while one match is mirrored, and the rules
/// for which of two states wins. Pure logic: no transport, no UI.
final class LiveMatchStateTests: XCTestCase {
    private let phone = UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!
    private let watch = UUID(uuidString: "00000000-0000-0000-0000-0000000000BB")!  // sorts above the phone
    private let config = GameConfiguration(winningScore: .eleven, winByTwo: true)

    private func makeMatch() -> PickleballMatch {
        PickleballMatch(configuration: config, matchFormat: .bestOfThree, firstServingTeam: .teamA, proUnlocked: true, demoPointCap: nil)
    }

    private func firstState(from device: UUID, match: PickleballMatch? = nil) -> LiveMatchState {
        let match = match ?? makeMatch()
        return LiveMatchState(
            matchID: UUID(), snapshot: match.snapshot(startedAt: Date(timeIntervalSince1970: 100)),
            teamAName: "Delon & Sarah", teamBName: "Priya & Tom",
            teamAPlayers: [SyncedPlayerRef(name: "Delon"), SyncedPlayerRef(name: "Sarah")],
            teamBPlayers: [SyncedPlayerRef(name: "Priya"), SyncedPlayerRef(name: "Tom")],
            gameCompletionDates: [], deviceID: device
        )
    }

    /// The next state after one more point, made on `device`.
    private func afterAPoint(_ state: LiveMatchState, on device: UUID, team: Team = .teamA) -> LiveMatchState {
        let match = PickleballMatch(resuming: state.snapshot, proUnlocked: true, demoPointCap: nil)
        match.recordPoint(for: team)
        return state.advanced(deviceID: device, snapshot: match.snapshot(startedAt: state.snapshot.startedAt), gameCompletionDates: state.gameCompletionDates)
    }

    // MARK: Versions

    func testVersionsOrderByRevisionThenDevice() {
        XCTAssertLessThan(StateVersion(revision: 1, deviceID: watch), StateVersion(revision: 2, deviceID: phone))
        XCTAssertLessThan(StateVersion(revision: 2, deviceID: phone), StateVersion(revision: 2, deviceID: watch))
        XCTAssertEqual(StateVersion(revision: 2, deviceID: phone), StateVersion(revision: 2, deviceID: phone))
    }

    func testAFirstStateStartsAtRevisionOneBuiltOnNothing() {
        let state = firstState(from: phone)
        XCTAssertEqual(state.version, StateVersion(revision: 1, deviceID: phone))
        XCTAssertEqual(state.baseRevision, 0)
        XCTAssertEqual(state.phase, .live)
    }

    func testAnAdvancedStateIsBuiltOnTheRevisionItCameFrom() {
        let first = firstState(from: phone)
        let next = afterAPoint(first, on: watch)
        XCTAssertEqual(next.version, StateVersion(revision: 2, deviceID: watch))
        XCTAssertEqual(next.baseRevision, 1)
        XCTAssertEqual(next.matchID, first.matchID, "the same match")
    }

    func testAStateSurvivesTheWire() throws {
        let state = afterAPoint(firstState(from: phone), on: phone)
        let decoded = try JSONDecoder().decode(LiveMatchState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded, state)
    }

    func testAMatchStateFitsComfortablyInOneMessage() throws {
        // A best-of-3 with a game or two played: the Watch's messages must stay small.
        let match = makeMatch()
        for _ in 0..<40 { match.recordPoint(for: .teamA) }
        let state = firstState(from: phone, match: match)
        let bytes = try JSONEncoder().encode(state).count
        XCTAssertLessThan(bytes, 32_000, "was \(bytes) bytes")
    }

    // MARK: Deciding between two states

    func testTheNextStepFromTheOtherDeviceIsAppliedSilently() {
        let mine = firstState(from: phone)
        let theirs = afterAPoint(mine, on: watch)
        XCTAssertEqual(LiveMatchState.decide(incoming: theirs, local: mine), .apply)
    }

    func testCatchingUpAfterMissingStatesIsAppliedSilently() {
        let mine = firstState(from: phone)
        var theirs = mine
        for _ in 0..<5 { theirs = afterAPoint(theirs, on: watch) }  // revisions 2...6 built on each other
        XCTAssertEqual(LiveMatchState.decide(incoming: theirs, local: mine), .apply)
    }

    func testTheSameStateAgainChangesNothing() {
        let state = afterAPoint(firstState(from: phone), on: phone)
        XCTAssertEqual(LiveMatchState.decide(incoming: state, local: state), .ignore)
    }

    func testAnOlderStateMeansTheOtherDeviceShouldGetMine() {
        let base = firstState(from: phone)
        let older = afterAPoint(base, on: watch)
        let mine = afterAPoint(older, on: phone)
        XCTAssertEqual(LiveMatchState.decide(incoming: older, local: mine), .sendMine)
    }

    func testBothDevicesChangingTheMatchAtOnceHasOneWinnerAndTheLoserIsTold() {
        let base = firstState(from: phone)
        let phonePoint = afterAPoint(base, on: phone, team: .teamA)   // revision 2 from the phone
        let watchPoint = afterAPoint(base, on: watch, team: .teamB)   // revision 2 from the Watch (higher id)

        XCTAssertEqual(LiveMatchState.decide(incoming: watchPoint, local: phonePoint), .applyReplacingMyChanges,
                       "the phone loses and shows the note")
        XCTAssertEqual(LiveMatchState.decide(incoming: phonePoint, local: watchPoint), .sendMine,
                       "the Watch wins and sends its state so the phone converges")
    }

    func testAnotherMatchIsNeverApplied() {
        let mine = firstState(from: phone)
        let other = firstState(from: watch)
        XCTAssertEqual(LiveMatchState.decide(incoming: other, local: mine), .ignore)
    }

    func testAStateFromANewerAppVersionIsIgnored() {
        let mine = firstState(from: phone)
        var theirs = afterAPoint(mine, on: watch)
        theirs.schemaVersion = LiveMatchState.currentSchemaVersion + 1
        XCTAssertEqual(LiveMatchState.decide(incoming: theirs, local: mine), .ignore)
    }

    func testAnEndedStateReplacesALiveOne() {
        let mine = firstState(from: phone)
        let ended = mine.advanced(deviceID: watch, snapshot: mine.snapshot, gameCompletionDates: [], phase: .ended)
        XCTAssertEqual(LiveMatchState.decide(incoming: ended, local: mine), .apply)
        XCTAssertEqual(ended.phase, .ended)
    }

    // MARK: Offering to follow

    private func makeStore() -> EndedMatchIDStore {
        let suite = "LiveMatchStateTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return EndedMatchIDStore(suiteName: suite)
    }

    func testALiveMatchFromTheOtherDeviceIsOfferedToFollow() {
        XCTAssertTrue(LiveMatchState.shouldOfferFollow(firstState(from: watch), ended: makeStore()))
    }

    func testAnEndedOrCancelledMatchIsNeverOffered() {
        let store = makeStore()
        let live = firstState(from: watch)
        let ended = live.advanced(deviceID: watch, snapshot: live.snapshot, gameCompletionDates: [], phase: .ended)
        XCTAssertFalse(LiveMatchState.shouldOfferFollow(ended, ended: store))
        let cancelled = live.advanced(deviceID: watch, snapshot: live.snapshot, gameCompletionDates: [], phase: .cancelled)
        XCTAssertFalse(LiveMatchState.shouldOfferFollow(cancelled, ended: store))
    }

    func testAMatchThatEndedHereIsNotOfferedAgainFromAnOldCachedState() {
        let store = makeStore()
        let live = firstState(from: watch)
        store.insert(live.matchID)
        XCTAssertFalse(LiveMatchState.shouldOfferFollow(live, ended: store))
    }

    func testAStateFromANewerAppIsNotOffered() {
        var live = firstState(from: watch)
        live.schemaVersion = LiveMatchState.currentSchemaVersion + 1
        XCTAssertFalse(LiveMatchState.shouldOfferFollow(live, ended: makeStore()))
    }

    func testTheEndedListRemembersTheLastTwentyOnly() {
        let store = makeStore()
        let ids = (0..<25).map { _ in UUID() }
        ids.forEach(store.insert)
        XCTAssertFalse(store.contains(ids[0]))
        XCTAssertTrue(store.contains(ids[24]))
        XCTAssertEqual(store.ids.count, 20)
    }

    // MARK: Applying in place

    func testApplyingAStateKeepsTheSameMatchObject() {
        let local = makeMatch()
        let remote = makeMatch()
        for _ in 0..<5 { remote.recordPoint(for: .teamA) }
        let before = ObjectIdentifier(local)

        let applied = local.apply(remote.snapshot(startedAt: Date()), proUnlocked: true, demoPointCap: nil)

        XCTAssertTrue(applied)
        XCTAssertEqual(ObjectIdentifier(local), before, "ScoringView resets its prompts when the object changes")
        XCTAssertEqual(local.currentGame.state.teamAScore, remote.currentGame.state.teamAScore)
        XCTAssertEqual(local.currentGame.state.servingTeam, remote.currentGame.state.servingTeam)
    }

    func testApplyingAStateCarriesGamesWonAndHistory() {
        let local = makeMatch()
        let remote = makeMatch()
        playOutGame(remote, winner: .teamB)
        remote.recordPoint(for: .teamB)

        XCTAssertTrue(local.apply(remote.snapshot(startedAt: Date()), proUnlocked: true, demoPointCap: nil))

        XCTAssertEqual(local.completedGames.count, 1)
        XCTAssertEqual(local.gamesWon(for: .teamB), 1)
        XCTAssertTrue(local.currentGame.canUndo, "the undo history came across")
        local.undo()
        XCTAssertEqual(local.currentGame.state.teamBScore, 0)
    }

    func testAStateForADifferentMatchFormatIsRefused() {
        let local = makeMatch()
        let other = PickleballMatch(configuration: config, matchFormat: .bestOfOne, firstServingTeam: .teamA, proUnlocked: true, demoPointCap: nil)
        XCTAssertFalse(local.apply(other.snapshot(startedAt: Date()), proUnlocked: true, demoPointCap: nil))
    }

    // MARK: Device id

    func testADeviceKeepsTheSameIDForGood() {
        let suite = "LiveDeviceID-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite)!
        let first = LiveMatchReplicator.deviceID(userDefaults: defaults)
        XCTAssertEqual(LiveMatchReplicator.deviceID(userDefaults: defaults), first)
        XCTAssertNotEqual(LiveMatchReplicator.deviceID(userDefaults: UserDefaults(suiteName: "other-\(suite)")!), first)
        UserDefaults(suiteName: "other-\(suite)")?.removePersistentDomain(forName: "other-\(suite)")
    }
}
