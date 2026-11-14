import XCTest
import SwiftData
@testable import PickleballKit

/// A match gets an id when it starts, and every save of it (the Watch's at the
/// deciding point, the phone's at Finish Match) uses that id.
@MainActor
final class MatchIDTests: XCTestCase {
    private var suite = ""
    private var repository: MatchRepository!

    override func setUp() async throws {
        let suite = "MatchIDTests-\(UUID().uuidString)"
        self.suite = suite
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        repository = MatchRepository(modelContext: ModelContext(try PersistenceContainer.makeInMemoryContainer()))
    }

    private func makeSession() -> StandaloneMatchSession {
        StandaloneMatchSession(
            repository: repository,
            pendingSync: PendingSyncStore(suiteName: suite),
            playersStore: WatchPlayersStore(suiteName: suite)
        )
    }

    private func playOutMatch(_ session: StandaloneMatchSession) {
        var taps = 0
        while !session.isMatchOver, taps < 400 {
            session.acknowledgeSideSwitchNotice()
            if session.isGameOver { session.startNextGame() }
            session.recordPoint(for: .teamA)
            taps += 1
        }
        XCTAssertTrue(session.isMatchOver)
    }

    // MARK: The snapshot

    func testASnapshotKeepsItsMatchID() throws {
        let match = PickleballMatch(configuration: GameConfiguration(), matchFormat: .bestOfOne, firstServingTeam: .teamA, proUnlocked: true, demoPointCap: nil)
        let id = UUID()
        let decoded = try JSONDecoder().decode(
            MatchSnapshot.self, from: JSONEncoder().encode(match.snapshot(startedAt: Date(), matchID: id))
        )
        XCTAssertEqual(decoded.matchID, id)
    }

    func testASnapshotSavedBeforeMatchIDsExistedStillLoads() throws {
        let match = PickleballMatch(configuration: GameConfiguration(), matchFormat: .bestOfOne, firstServingTeam: .teamA, proUnlocked: true, demoPointCap: nil)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(match.snapshot(startedAt: Date()))) as? [String: Any]
        )
        object.removeValue(forKey: "matchID")
        let decoded = try JSONDecoder().decode(MatchSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.matchID)
    }

    func testTheRepositoryReturnsTheMatchIDOfTheResumedMatch() throws {
        let match = PickleballMatch(configuration: GameConfiguration(), matchFormat: .bestOfOne, firstServingTeam: .teamA, proUnlocked: true, demoPointCap: nil)
        let id = UUID()
        try repository.saveInProgressSnapshot(for: match, startedAt: Date(), matchID: id)
        XCTAssertEqual(try repository.loadInProgressMatch(proUnlocked: true, demoPointCap: nil)?.matchID, id)
    }

    // MARK: The Watch session

    func testAMatchGetsAnIDWhenItStarts() {
        let session = makeSession()
        session.start(configuration: GameConfiguration(), format: .bestOfOne, firstServingTeam: .teamA)
        let first = session.matchID
        session.abandon()
        session.start(configuration: GameConfiguration(), format: .bestOfOne, firstServingTeam: .teamA)
        XCTAssertNotEqual(session.matchID, first, "a new match, a new id")
    }

    func testTheIDSurvivesARelaunchMidMatch() {
        let first = makeSession()
        first.start(configuration: GameConfiguration(), format: .bestOfThree, firstServingTeam: .teamA)
        first.recordPoint(for: .teamA)

        let relaunched = makeSession()
        XCTAssertTrue(relaunched.resumeIfNeeded())

        XCTAssertEqual(relaunched.matchID, first.matchID)
    }

    func testTheSavedMatchUsesTheMatchID() throws {
        let session = makeSession()
        session.start(configuration: GameConfiguration(), format: .bestOfOne, firstServingTeam: .teamA)
        let id = session.matchID

        playOutMatch(session)

        let saved = try XCTUnwrap(repository.fetchMatchRecord(id: id), "saved under the id the match started with")
        XCTAssertEqual(saved.id, id)
    }

    func testUndoingAndReplayingTheDecidingPointSavesUnderTheSameID() throws {
        let session = makeSession()
        session.start(configuration: GameConfiguration(), format: .bestOfOne, firstServingTeam: .teamA)
        let id = session.matchID
        playOutMatch(session)
        session.undo()
        XCTAssertNil(try repository.fetchMatchRecord(id: id), "the undo removed the saved match")

        playOutMatch(session)

        XCTAssertNotNil(try repository.fetchMatchRecord(id: id))
        XCTAssertEqual(try repository.fetchMatchHistory().count, 1)
    }
}
