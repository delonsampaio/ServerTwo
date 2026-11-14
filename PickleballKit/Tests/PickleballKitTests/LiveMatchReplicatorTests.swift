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
}
