import XCTest
import SwiftData
@testable import PickleballKit

/// A match's players as references (a saved player's id and name, or just a name
/// typed on the Watch) become saved players when the phone finishes the match.
final class MatchRepositoryResolvePlayersTests: XCTestCase {
    private func makeRepository() throws -> (MatchRepository, ModelContext) {
        let context = ModelContext(try PersistenceContainer.makeInMemoryContainer())
        return (MatchRepository(modelContext: context), context)
    }

    func testAKnownIDGivesThatPlayerEvenIfItWasRenamed() throws {
        let (repository, _) = try makeRepository()
        let mike = try XCTUnwrap(try repository.upsertSavedPlayer(name: "Mike"))
        mike.name = "Michael"

        let resolved = try repository.resolvePlayers([SyncedPlayerRef(savedPlayerID: mike.id, name: "Mike")])

        let ids: [UUID] = resolved.map { $0.id }
        let mikeID: UUID = mike.id
        XCTAssertEqual(ids, [mikeID])
    }

    func testAnIDThatIsGoneIsSkippedNotBroughtBack() throws {
        // A player deleted since the match began stays deleted.
        let (repository, context) = try makeRepository()
        let before = try repository.fetchAllSavedPlayers().count

        let resolved = try repository.resolvePlayers([SyncedPlayerRef(savedPlayerID: UUID(), name: "Gone")])

        XCTAssertTrue(resolved.isEmpty)
        XCTAssertEqual(try repository.fetchAllSavedPlayers().count, before)
    }

    func testANameWithoutAnIDMatchesAnExistingPlayerIgnoringCase() throws {
        let (repository, context) = try makeRepository()
        let sarah = try XCTUnwrap(try repository.upsertSavedPlayer(name: "Sarah"))
        let before = try repository.fetchAllSavedPlayers().count

        let resolved = try repository.resolvePlayers([SyncedPlayerRef(name: "sarah")])

        let ids: [UUID] = resolved.map { $0.id }
        let sarahID: UUID = sarah.id
        XCTAssertEqual(ids, [sarahID])
        XCTAssertEqual(try repository.fetchAllSavedPlayers().count, before)
    }

    func testANewNameWithoutAnIDBecomesANewSavedPlayerOnce() throws {
        let (repository, context) = try makeRepository()

        let first = try repository.resolvePlayers([SyncedPlayerRef(name: "Priya")])
        try context.save()
        let second = try repository.resolvePlayers([SyncedPlayerRef(name: "priya")])

        XCTAssertEqual(first.first?.name, "Priya")
        let firstIDs: [UUID] = first.map { $0.id }
        let secondIDs: [UUID] = second.map { $0.id }
        XCTAssertEqual(secondIDs, firstIDs, "the next match finds the player made by the first")
        XCTAssertEqual(try repository.fetchAllSavedPlayers().count, 1)
    }

    func testTheSameNameTwiceInOneMatchIsOnePlayer() throws {
        let (repository, _) = try makeRepository()
        let resolved = try repository.resolvePlayers([SyncedPlayerRef(name: "Tom"), SyncedPlayerRef(name: "TOM")])
        let ids: [UUID] = resolved.map { $0.id }
        XCTAssertEqual(Set(ids).count, 1)
    }

    func testBlankNamesAreIgnored() throws {
        let (repository, _) = try makeRepository()
        XCTAssertTrue(try repository.resolvePlayers([SyncedPlayerRef(name: "   ")]).isEmpty)
    }
}
