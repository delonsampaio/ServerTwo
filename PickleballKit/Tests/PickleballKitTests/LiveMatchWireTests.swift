import XCTest
import os
@testable import PickleballKit

/// WatchConnectivity keeps one application-context dictionary per direction and
/// each update replaces it, so the live match must travel inside the contexts
/// that already carry the Pro flag, the players and the layout.
final class LiveMatchWireTests: XCTestCase {
    private let phone = UUID()
    private let t = Date(timeIntervalSince1970: 5_000)

    private func liveState() -> LiveMatchState {
        let match = PickleballMatch(configuration: GameConfiguration(), matchFormat: .bestOfThree, firstServingTeam: .teamA, proUnlocked: true, demoPointCap: nil)
        match.recordPoint(for: .teamA)
        return LiveMatchState(
            matchID: UUID(), snapshot: match.snapshot(startedAt: t), teamAName: "A", teamBName: "B",
            teamAPlayers: [], teamBPlayers: [], gameCompletionDates: [], deviceID: phone
        )
    }

    // MARK: Phone to Watch

    func testThePhoneStateCarriesTheLiveMatchAlongsideEverythingElse() {
        let live = liveState()
        let choice = ScoringLayoutChoice(layout: .stacked, changedAt: t)
        let context = PhoneStateContext(
            proUnlocked: true, completedMatchCount: 2,
            players: [WatchPlayer(id: UUID(), name: "Ann", isMe: true)], scoringLayout: choice, liveMatch: live
        )

        let read = PhoneStateContext(applicationContext: context.applicationContext)

        XCTAssertEqual(read, context)
        XCTAssertEqual(read?.liveMatch, live)
        XCTAssertEqual(read?.scoringLayout, choice)
        XCTAssertEqual(read?.players?.map(\.name), ["Ann"])
    }

    func testPhoneStateWithoutALiveMatchReadsAsNone() {
        let context = PhoneStateContext(proUnlocked: false, completedMatchCount: 0)
        XCTAssertNil(context.applicationContext[LiveMatchWire.key])
        XCTAssertNil(PhoneStateContext(applicationContext: context.applicationContext)?.liveMatch)
    }

    func testAnUnreadableLiveMatchDoesNotSpoilThePhoneState() {
        var raw = PhoneStateContext(proUnlocked: true, completedMatchCount: 3).applicationContext
        raw[LiveMatchWire.key] = Data("not json".utf8)
        let context = PhoneStateContext(applicationContext: raw)
        XCTAssertEqual(context?.completedMatchCount, 3)
        XCTAssertNil(context?.liveMatch)
    }

    // MARK: Watch to phone

    func testTheWatchStateCarriesTheLayoutAndTheLiveMatchTogether() {
        let live = liveState()
        let choice = ScoringLayoutChoice(layout: .sideBySide, changedAt: t)
        let state = WatchStateContext(scoringLayout: choice, liveMatch: live)

        let read = WatchStateContext(applicationContext: state.applicationContext)

        XCTAssertEqual(read, state)
    }

    func testTheWatchStateWithOnlyALayoutStillReadsAsBefore() {
        // What an older Watch build sends: the layout choice's own keys.
        let choice = ScoringLayoutChoice(layout: .stacked, changedAt: t)
        let read = WatchStateContext(applicationContext: choice.wire)
        XCTAssertEqual(read?.scoringLayout, choice)
        XCTAssertNil(read?.liveMatch)
    }

    func testTheWatchStateWithOnlyALiveMatchReads() {
        let live = liveState()
        let read = WatchStateContext(applicationContext: WatchStateContext(scoringLayout: nil, liveMatch: live).applicationContext)
        XCTAssertEqual(read?.liveMatch, live)
        XCTAssertNil(read?.scoringLayout)
    }

    func testAnEmptyOrUnrelatedWatchContextIsNotAState() {
        XCTAssertNil(WatchStateContext(applicationContext: [:]))
        XCTAssertNil(WatchStateContext(applicationContext: ["something": 1]))
    }

    // MARK: Publisher

    @MainActor
    func testThePublisherSendsTheCurrentLiveMatchEachTime() {
        final class Pusher: PhoneStatePushing {
            private let lock = OSAllocatedUnfairLock<[PhoneStateContext]>(initialState: [])
            func push(_ context: PhoneStateContext) { lock.withLock { $0.append(context) } }
            var contexts: [PhoneStateContext] { lock.withLock { $0 } }
        }
        var live: LiveMatchState?
        let pusher = Pusher()
        let publisher = PhoneStatePublisher(pusher: pusher, isPro: { false }, completedMatchCount: { 0 }, liveMatch: { live })

        publisher.publish()
        live = liveState()
        publisher.publish()

        XCTAssertNil(pusher.contexts[0].liveMatch)
        XCTAssertEqual(pusher.contexts[1].liveMatch, live)
    }
}
