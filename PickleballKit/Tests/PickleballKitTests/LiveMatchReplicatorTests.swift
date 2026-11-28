import XCTest
@testable import PickleballKit

/// Two replicators (a phone and a Watch) joined by queues, so a test chooses
/// when each message arrives: in order, late, or crossing another one.
@MainActor
final class LiveMatchReplicatorTests: XCTestCase {
    @MainActor
    private final class Device {
        let id = UUID()
        let replicator: LiveMatchReplicator
        var outbox: [LiveMatchState] = []
        var reactions: [LiveMatchReplicator.Reaction] = []

        init(suite: String) {
            let box = OutboxBox()
            replicator = LiveMatchReplicator(deviceID: id, ended: EndedMatchIDStore(suiteName: suite), send: { box.items.append($0) })
            self.box = box
        }
        private let box: OutboxBox
        /// Messages this device has sent and the other has not yet received.
        var sent: [LiveMatchState] {
            get { box.items }
            set { box.items = newValue }
        }
    }
    private final class OutboxBox { var items: [LiveMatchState] = [] }

    private var phone: Device!
    private var watch: Device!
    private let config = GameConfiguration(winningScore: .eleven, winByTwo: true)

    override func setUp() async throws {
        let suiteA = "ReplicatorA-\(UUID().uuidString)", suiteB = "ReplicatorB-\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suiteA)?.removePersistentDomain(forName: suiteA)
            UserDefaults(suiteName: suiteB)?.removePersistentDomain(forName: suiteB)
        }
        phone = Device(suite: suiteA)
        watch = Device(suite: suiteB)
    }

    private func freshMatch() -> PickleballMatch {
        PickleballMatch(configuration: config, matchFormat: .bestOfThree, firstServingTeam: .teamA, proUnlocked: true, demoPointCap: nil)
    }

    private func begin(on device: Device, match: PickleballMatch? = nil) -> LiveMatchState {
        device.replicator.begin(
            matchID: UUID(), snapshot: (match ?? freshMatch()).snapshot(startedAt: Date(timeIntervalSince1970: 50)),
            teamAName: "A", teamBName: "B", teamAPlayers: [], teamBPlayers: [], gameCompletionDates: []
        )
    }

    /// One more point for `team` on top of what `device` currently holds.
    @discardableResult
    private func score(on device: Device, team: Team = .teamA) -> LiveMatchState? {
        guard let state = device.replicator.state else { return nil }
        let match = PickleballMatch(resuming: state.snapshot, proUnlocked: true, demoPointCap: nil)
        match.recordPoint(for: team)
        return device.replicator.localChange(snapshot: match.snapshot(startedAt: state.snapshot.startedAt, matchID: state.matchID), gameCompletionDates: [])
    }

    /// Delivers everything `from` has sent to `to`, in order.
    private func deliver(from: Device, to: Device) {
        let messages = from.sent
        from.sent = []
        for message in messages { to.reactions.append(to.replicator.receive(message)) }
    }

    private func settle() {
        for _ in 0..<5 { deliver(from: phone, to: watch); deliver(from: watch, to: phone) }
    }

    // MARK: Starting and following

    func testAStartedMatchIsSentAndTheOtherDeviceIsOfferedIt() {
        let started = begin(on: phone)
        deliver(from: phone, to: watch)
        XCTAssertEqual(watch.reactions, [.offerFollow(started)])
        XCTAssertNil(watch.replicator.state, "not joined until the person says so")
    }

    func testFollowingAdoptsTheStateAndSendsNothingBack() {
        let started = begin(on: phone)
        deliver(from: phone, to: watch)

        watch.replicator.follow(started)

        XCTAssertEqual(watch.replicator.state, started)
        XCTAssertTrue(watch.sent.isEmpty, "adopting never bumps the revision or sends")
    }

    // MARK: Steady state

    func testAPointOnOneDeviceReachesTheOtherAsASilentNextStep() {
        let started = begin(on: phone)
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)
        watch.reactions = []

        let after = score(on: phone)!
        deliver(from: phone, to: watch)

        XCTAssertEqual(watch.reactions, [.apply(after, replacedMyChanges: false)])
        XCTAssertEqual(watch.replicator.state, after)
    }

    func testPointsFromBothDevicesInTurnNeverEcho() {
        let started = begin(on: phone)
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)

        score(on: phone); settle()
        score(on: watch); settle()
        score(on: phone); settle()

        XCTAssertEqual(phone.replicator.state, watch.replicator.state)
        XCTAssertEqual(phone.replicator.state?.version.revision, 4)
        XCTAssertTrue(phone.sent.isEmpty && watch.sent.isEmpty, "nothing left bouncing between them")
    }

    // MARK: Conflicts

    func testBothDevicesScoringAtOnceEndsWithOneWinnerAndOneNote() {
        let started = begin(on: phone)
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)
        phone.reactions = []; watch.reactions = []

        score(on: phone, team: .teamA)   // crosses on the way
        score(on: watch, team: .teamB)
        settle()

        XCTAssertEqual(phone.replicator.state, watch.replicator.state, "converged")
        let expectedWinner = phone.id.uuidString > watch.id.uuidString ? phone.id : watch.id  // the higher id wins a tie
        XCTAssertEqual(phone.replicator.state?.version.deviceID, expectedWinner)
        let notes = (phone.reactions + watch.reactions).filter {
            if case .apply(_, true) = $0 { return true } else { return false }
        }
        XCTAssertEqual(notes.count, 1, "only the device that lost is told")
    }

    func testAnOldStateArrivingLateMakesTheOtherDeviceSendItsOwn() {
        let started = begin(on: phone)
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)
        let stale = score(on: phone)!          // revision 2, held back
        phone.sent = []
        score(on: phone)                       // revision 3
        phone.sent = []

        // The Watch only now hears about revision 2 from the phone's side.
        _ = phone.replicator.receive(stale)

        XCTAssertEqual(phone.sent.last?.version.revision, 3, "sends its newer state so the other side converges")
    }

    func testAStateForAnotherMatchWhileInOneIsOfferedNotApplied() {
        _ = begin(on: phone)
        let other = begin(on: watch)
        deliver(from: watch, to: phone)
        XCTAssertEqual(phone.reactions.last, .offerFollow(other))
    }

    // MARK: Ending

    func testAnEndedMatchReplacesTheLiveOneOnTheOtherDevice() {
        let started = begin(on: phone)
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)
        watch.reactions = []

        let ended = phone.replicator.localChange(snapshot: started.snapshot, gameCompletionDates: [], phase: .ended)!
        deliver(from: phone, to: watch)

        XCTAssertEqual(watch.reactions, [.apply(ended, replacedMyChanges: false)])
        XCTAssertEqual(watch.replicator.state?.phase, .ended)
    }

    func testAnEndedMatchIsNeverOfferedAgainFromAnOldCachedState() {
        let started = begin(on: phone)
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)
        phone.replicator.localChange(snapshot: started.snapshot, gameCompletionDates: [], phase: .ended)
        deliver(from: phone, to: watch)
        watch.replicator.stop()          // the Watch drops its copy of the finished match
        watch.reactions = []

        // The system hands over the phone's old cached live state at the next launch.
        let reaction = watch.replicator.receive(started)

        XCTAssertEqual(reaction, .ignored)
    }

    func testACancelledMatchEndsTheOtherDevicesCopyToo() {
        let started = begin(on: watch)
        deliver(from: watch, to: phone)
        phone.replicator.follow(started)
        phone.reactions = []

        watch.replicator.localChange(snapshot: started.snapshot, gameCompletionDates: [], phase: .cancelled)
        deliver(from: watch, to: phone)

        XCTAssertEqual(phone.replicator.state?.phase, .cancelled)
        XCTAssertEqual(phone.reactions.count, 1)
    }

    func testStoppingForgetsTheMatch() {
        _ = begin(on: phone)
        phone.replicator.stop()
        XCTAssertNil(phone.replicator.state)
        XCTAssertNil(score(on: phone), "no match, nothing to change")
    }

    func testAStateFromANewerAppIsIgnored() {
        var started = begin(on: phone)
        started.schemaVersion = LiveMatchState.currentSchemaVersion + 1
        XCTAssertEqual(watch.replicator.receive(started), .ignored)
    }

    // MARK: Surviving a relaunch

    func testARelaunchedDeviceKeepsItsPlaceInTheMatch() {
        let suite = "ReplicatorStore-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let id = UUID()
        var sent: [LiveMatchState] = []
        let first = LiveMatchReplicator(deviceID: id, ended: EndedMatchIDStore(suiteName: suite), store: LiveMatchStateStore(suiteName: suite), send: { sent.append($0) })
        let match = freshMatch()
        first.begin(matchID: UUID(), snapshot: match.snapshot(startedAt: Date()), teamAName: "A", teamBName: "B", teamAPlayers: [], teamBPlayers: [], gameCompletionDates: [])
        match.recordPoint(for: .teamA)
        let before = first.localChange(snapshot: match.snapshot(startedAt: Date()), gameCompletionDates: [])!
        sent = []

        // The app is killed and started again.
        let second = LiveMatchReplicator(deviceID: id, ended: EndedMatchIDStore(suiteName: suite), store: LiveMatchStateStore(suiteName: suite), send: { sent.append($0) })
        let restored = second.restore()

        XCTAssertEqual(restored, before)
        XCTAssertEqual(second.state, before)
        XCTAssertTrue(sent.isEmpty, "restoring does not send by itself")
        second.resend()
        XCTAssertEqual(sent, [before], "the other device catches up when asked")
        match.recordPoint(for: .teamA)
        XCTAssertEqual(second.localChange(snapshot: match.snapshot(startedAt: Date()), gameCompletionDates: [])?.version.revision, before.version.revision + 1,
                       "carries on from where it was, not from revision 1")
    }

    func testStoppingForgetsTheStoredMatchToo() {
        let suite = "ReplicatorStore-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let replicator = LiveMatchReplicator(deviceID: UUID(), ended: EndedMatchIDStore(suiteName: suite), store: LiveMatchStateStore(suiteName: suite), send: { _ in })
        replicator.begin(matchID: UUID(), snapshot: freshMatch().snapshot(startedAt: Date()), teamAName: "A", teamBName: "B", teamAPlayers: [], teamBPlayers: [], gameCompletionDates: [])
        replicator.stop()
        XCTAssertNil(LiveMatchStateStore(suiteName: suite).load())
    }

    func testAFollowedMatchIsStoredToo() {
        let suite = "ReplicatorStore-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let started = begin(on: phone)
        let replicator = LiveMatchReplicator(deviceID: UUID(), ended: EndedMatchIDStore(suiteName: suite), store: LiveMatchStateStore(suiteName: suite), send: { _ in })
        replicator.follow(started)
        XCTAssertEqual(LiveMatchStateStore(suiteName: suite).load(), started)
    }

    // MARK: Acknowledgements (a prompt dismissed on one device closes on the other)

    /// `count` points for team A on top of what `device` holds (A serves first,
    /// so each one scores).
    private func scorePoints(on device: Device, _ count: Int) {
        for _ in 0..<count { score(on: device) }
    }

    /// One undo on top of what `device` holds.
    private func undo(on device: Device) {
        guard let state = device.replicator.state else { return }
        let match = PickleballMatch(resuming: state.snapshot, proUnlocked: true, demoPointCap: nil)
        match.undo()
        device.replicator.localChange(snapshot: match.snapshot(startedAt: state.snapshot.startedAt, matchID: state.matchID), gameCompletionDates: [])
    }

    private func bestOfOneStart() -> LiveMatchState {
        let match = PickleballMatch(configuration: config, matchFormat: .bestOfOne, firstServingTeam: .teamA, proUnlocked: true, demoPointCap: nil)
        return begin(on: phone, match: match)
    }

    func testADismissalReachesTheOtherDeviceWithoutChangingTheVersion() {
        let started = bestOfOneStart()
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)
        scorePoints(on: phone, 6); settle()
        let crossing = LivePrompt.sideSwitch(gameIndex: 0, direction: .switchSides)
        let version = phone.replicator.state?.version

        phone.replicator.acknowledge(crossing)
        deliver(from: phone, to: watch)

        XCTAssertTrue(watch.replicator.isAcknowledged(crossing))
        XCTAssertEqual(phone.replicator.state?.version, version, "a dismissal is not a change to the match")
        XCTAssertEqual(watch.replicator.state?.version, version)
        XCTAssertTrue(watch.sent.isEmpty, "taking it in sends nothing back")
    }

    func testADismissalSurvivesTheNextPointFromEitherDevice() {
        let started = bestOfOneStart()
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)
        scorePoints(on: phone, 6); settle()
        let crossing = LivePrompt.sideSwitch(gameIndex: 0, direction: .switchSides)
        watch.replicator.acknowledge(crossing)
        deliver(from: watch, to: phone)

        score(on: phone)
        settle()

        XCTAssertTrue(phone.replicator.isAcknowledged(crossing))
        XCTAssertTrue(watch.replicator.isAcknowledged(crossing))
    }

    func testDismissingTheSamePromptTwiceSendsOnce() {
        _ = bestOfOneStart()
        scorePoints(on: phone, 6)
        phone.sent = []
        let crossing = LivePrompt.sideSwitch(gameIndex: 0, direction: .switchSides)
        phone.replicator.acknowledge(crossing)
        phone.replicator.acknowledge(crossing)
        XCTAssertEqual(phone.sent.count, 1)
    }

    func testCrossingTheThresholdAgainAfterAnUndoNeedsItsOwnDismissal() {
        // On devices: cross 6, OK, undo, cross 6 again. The second "Switch
        // sides" must neither be skipped nor be closed by the first OK.
        let started = bestOfOneStart()
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)
        let crossing = LivePrompt.sideSwitch(gameIndex: 0, direction: .switchSides)
        scorePoints(on: phone, 6); settle()
        phone.replicator.acknowledge(crossing); settle()
        XCTAssertTrue(watch.replicator.isAcknowledged(crossing))

        undo(on: phone); settle()
        XCTAssertFalse(watch.replicator.isAcknowledged(crossing), "the court changed since that OK")
        scorePoints(on: phone, 1); settle()
        XCTAssertFalse(watch.replicator.isAcknowledged(crossing), "a new crossing is not dismissed yet")

        phone.sent = []
        phone.replicator.acknowledge(crossing)
        XCTAssertEqual(phone.sent.count, 1, "and its OK is sent, not taken for the old one")
        settle()
        XCTAssertTrue(watch.replicator.isAcknowledged(crossing))
    }

    func testAGameOverAgainAfterAnUndoNeedsItsOwnDismissal() {
        let started = begin(on: phone)
        deliver(from: phone, to: watch)
        watch.replicator.follow(started)
        let gameOver = LivePrompt.gameOver(gameNumber: 1)
        scorePoints(on: phone, 11); settle()
        watch.replicator.acknowledge(gameOver); settle()
        XCTAssertTrue(phone.replicator.isAcknowledged(gameOver))

        undo(on: phone); settle()     // back into game 1
        scorePoints(on: phone, 1); settle()   // game 1 ends again

        XCTAssertFalse(phone.replicator.isAcknowledged(gameOver))
        XCTAssertFalse(watch.replicator.isAcknowledged(gameOver))
    }

    func testAStateFromBeforeAcknowledgementsExistedStillReads() throws {
        let started = begin(on: phone)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(started)) as? [String: Any])
        object.removeValue(forKey: "acknowledgements")
        object.removeValue(forKey: "sideFlagChangedAt")
        object.removeValue(forKey: "gameCountChangedAt")
        let decoded = try JSONDecoder().decode(LiveMatchState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded.version, started.version)
        XCTAssertTrue(decoded.acknowledged.isEmpty)
    }
}
