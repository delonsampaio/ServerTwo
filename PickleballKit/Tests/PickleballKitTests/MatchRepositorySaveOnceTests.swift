import XCTest
import SwiftData
@testable import PickleballKit

/// A match that two devices touched is saved once: the phone's Finish Match and
/// the Watch's own save of the same match use the same id.
final class MatchRepositorySaveOnceTests: XCTestCase {
    private func makeRepository() throws -> (MatchRepository, ModelContext) {
        let context = ModelContext(try PersistenceContainer.makeInMemoryContainer())
        return (MatchRepository(modelContext: context), context)
    }

    private func finishedMatch() -> PickleballMatch {
        let match = PickleballMatch(
            configuration: GameConfiguration(winningScore: .eleven, winByTwo: true),
            matchFormat: .bestOfOne, firstServingTeam: .teamA, proUnlocked: true, demoPointCap: nil
        )
        playOutGame(match, winner: .teamA)
        return match
    }

    func testSavingTheSameMatchIdTwiceKeepsOneRecord() throws {
        let (repository, context) = try makeRepository()
        let id = UUID()
        let match = finishedMatch()

        let first = try repository.saveCompletedMatch(match, teamAName: "A", teamBName: "B", startedAt: Date(), id: id)
        let second = try repository.saveCompletedMatch(match, teamAName: "A", teamBName: "B", startedAt: Date(), id: id)

        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MatchRecord>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<GameRecord>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<TeamSide>()), 2)
    }

    func testSavingDifferentIdsStillKeepsBothMatches() throws {
        let (repository, context) = try makeRepository()
        let match = finishedMatch()

        try repository.saveCompletedMatch(match, teamAName: "A", teamBName: "B", startedAt: Date())
        try repository.saveCompletedMatch(match, teamAName: "A", teamBName: "B", startedAt: Date())

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MatchRecord>()), 2)
    }

    func testAnImportedMatchIsNotSavedAgainByFinishMatchWithTheSameId() throws {
        // The Watch finished first and its copy was imported; the phone's own
        // Finish Match for the same id then finds it and does not add a second.
        let (repository, context) = try makeRepository()
        let id = UUID()
        try repository.saveCompletedMatch(finishedMatch(), teamAName: "A", teamBName: "B", startedAt: Date(), id: id)

        let again = try repository.saveCompletedMatch(finishedMatch(), teamAName: "A", teamBName: "B", startedAt: Date(), id: id)

        XCTAssertEqual(again.id, id)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MatchRecord>()), 1)
    }
}
