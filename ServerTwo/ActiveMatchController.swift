import Observation
import SwiftData
import PickleballKit
import Foundation

enum ActiveMatchControllerError: Error, Equatable {
    case noActiveMatch
}

/// A live match's full in-memory state — bundled together (rather than kept
/// as separate optional properties on the controller) so `finishMatch()` and
/// `persistSnapshot()` can't observe a half-populated combination, e.g. a
/// `match` with no `startedAt`.
private struct ActiveMatchInfo {
    let match: PickleballMatch
    let startedAt: Date
    /// Created when the match starts; every save of it uses it, so a match the
    /// Watch also saved is recognised instead of saved twice.
    let matchID: UUID
    let teamAName: String
    let teamBName: String
    /// References (a saved player's id and name, or just a name typed on the
    /// Watch), never `SavedPlayer` objects — see `PendingMatchSetup`'s doc
    /// comment for why. They become saved players when the match is saved.
    let teamAPlayers: [SyncedPlayerRef]
    let teamBPlayers: [SyncedPlayerRef]

    var teamAPlayerIDs: [UUID] { teamAPlayers.compactMap(\.savedPlayerID) }
    var teamBPlayerIDs: [UUID] { teamBPlayers.compactMap(\.savedPlayerID) }
}

/// The match lifecycle end to end: nothing going on, a setup staged but
/// awaiting the first-serve coin flip, or a live scoring match. Modeled as
/// one enum rather than independent optionals (`match: PickleballMatch?`
/// alongside `pendingSetup: PendingMatchSetup?`) so an impossible
/// combination — both set at once, or a match with no start time — simply
/// can't be represented.
private enum MatchLifecycleState {
    case idle
    case staged(PendingMatchSetup)
    case active(ActiveMatchInfo)
}

/// Owns the one live `PickleballMatch`, wraps `MatchRepository`, and is the
/// single place that persists an in-progress snapshot after every mutation.
/// `@MainActor` because this is the first real UI call site for
/// `PickleballMatch`/`MatchRepository` — see this plan's Global Constraints.
@MainActor
@Observable
final class ActiveMatchController {
    /// Not `private` only so the tests can assert on what is stored and cleared.
    enum Keys {
        /// Last known Pro entitlement, a seed for the first frame only (see
        /// `proUnlocked`). Not a purchase record: the old mock flag
        /// (`mockProUnlocked`) is deliberately not migrated into it.
        static let proEntitlementCache = "proEntitlementCache"
        static let activeTeamAName = "activeMatchTeamAName"
        static let activeTeamBName = "activeMatchTeamBName"
        /// `[String]` of `UUID.uuidString`, written next to the names so a
        /// resumed match can still be attributed to its saved players.
        static let activeTeamAPlayerIDs = "activeMatchTeamAPlayerIDs"
        static let activeTeamBPlayerIDs = "activeMatchTeamBPlayerIDs"
        /// The players as references (JSON), which keep a name that has no
        /// saved player yet. The id keys above are only read for a match saved
        /// before these existed.
        static let activeTeamAPlayers = "activeMatchTeamAPlayers"
        static let activeTeamBPlayers = "activeMatchTeamBPlayers"
        /// `[String: Bool]` (game index as a string -> explicit swap flag) per
        /// team; see `StartingSideOverrides`.
        static let activeTeamAStartingSidesSwapped = "activeMatchTeamAStartingSidesSwapped"
        static let activeTeamBStartingSidesSwapped = "activeMatchTeamBStartingSidesSwapped"
        /// Completed matches ever saved on this device, never decreased. The
        /// demo gate reads this next to the history count so deleting the one
        /// free match cannot reopen the free demo.
        static let lifetimeCompletedMatchCount = "lifetimeCompletedMatchCount"
    }

    private var lifecycleState: MatchLifecycleState = .idle

    var match: PickleballMatch? {
        if case .active(let info) = lifecycleState { return info.match }
        return nil
    }

    /// Non-nil exactly when a match has been staged (Setup's "Start Match"
    /// was tapped) but the first-serve coin flip hasn't resolved yet — the
    /// signal `RootTabView` uses to show the coin-flip screen instead of
    /// either Setup or live scoring.
    var pendingMatchSetup: PendingMatchSetup? {
        if case .staged(let setup) = lifecycleState { return setup }
        return nil
    }

    /// The id the active match is saved under; `nil` when none is active.
    var activeMatchID: UUID? {
        if case .active(let info) = lifecycleState { return info.matchID }
        return nil
    }

    var teamAName: String {
        if case .active(let info) = lifecycleState { return info.teamAName }
        return "Team A"
    }

    var teamBName: String {
        if case .active(let info) = lifecycleState { return info.teamBName }
        return "Team B"
    }

    /// Set by either cancel method, consumed once by `MatchSetupView` to
    /// restore the names/rules of whatever was just canceled — cancelling
    /// is usually "wrong setting" or "redo the coin flip," not "I never
    /// want to play these people," so retyping everyone from scratch would
    /// be exactly the friction Rematch/Quick Start already exist to avoid.
    private(set) var lastCanceledSetup: PendingMatchSetup?

    func clearLastCanceledSetup() {
        lastCanceledSetup = nil
    }

    /// Positional with `match?.completedGames` — index `i` is when game
    /// `i`'s winning point was recorded. `nil` entries are games that
    /// completed before this session's own timestamp capture began (a
    /// crash-resumed match's pre-crash games — see `resumeIfNeeded`
    /// below), never a placeholder for "forgot to record." Never
    /// persisted to `GameRecord`/`MatchRecord` directly — `finishMatch()`
    /// hands the whole array to `saveCompletedMatch`, which is the only
    /// place it's written to disk.
    private(set) var gameCompletionDates: [Date?] = []

    /// Live, persisted display state for the partner positions on the score
    /// cards (see `StartingSideOverrides`). Observed, so the cards update when
    /// the correction sheet changes it.
    private var startingSideOverrides = StartingSideOverrides()

    private let repository: MatchRepository
    private let userDefaults: UserDefaults
    /// Mirrors the live match onto the Lock Screen / Dynamic Island. A `let`
    /// (never observed by SwiftUI) and fire-and-forget: it can never fail or
    /// delay scoring. The default is a no-op host; `MyApp` injects the real one.
    private let liveActivity: LiveActivityController

    /// Whether Pro is unlocked. `StoreManager` is the source of truth and pushes
    /// every refreshed entitlement in here; the value persisted below only
    /// seeds the first frame so a paying user never sees a locked flash while
    /// StoreKit is read at launch. Losing Pro mid-match (a refund) never
    /// interrupts the live match: this only gates starting the next one.
    var proUnlocked: Bool {
        didSet {
            userDefaults.set(proUnlocked, forKey: Keys.proEntitlementCache)
            onDemoStateChanged?()
        }
    }

    /// Called when what the Watch needs for its free-demo gate changed: the Pro
    /// flag, or the completed-match count. `MyApp` uses it to push both to the
    /// Watch.
    var onDemoStateChanged: (@MainActor () -> Void)?

    /// What the demo gate counts, for the Watch to share the budget.
    var completedMatchCount: Int {
        effectiveCompletedMatchCount(historyCount: currentHistoryCount())
    }

    /// How many full matches a free user may complete before `canStartNewMatch`
    /// turns false. Not `let`: XCUITests override this (see `MyApp`'s
    /// `applyTestOverridesIfNeeded`). The demo gate lives entirely here, at
    /// match-start — `PickleballMatch` is always given a `nil` point cap
    /// (below), so a free user's match is never interrupted mid-game; they
    /// play it all the way to a real finish, see it in History, and only
    /// hit the paywall when trying to start another one.
    var demoMatchLimit: Int = 1

    /// True if the user may start a new match: either they're unlocked, or
    /// they haven't yet used up `demoMatchLimit` completed matches.
    ///
    /// The count is the larger of the persisted lifetime counter and the
    /// history count. History alone would let a free user finish a match,
    /// delete it and play again; the counter alone would miss matches saved
    /// before the counter existed (it starts at 0 for them, so history decides).
    var canStartNewMatch: Bool {
        guard !proUnlocked else { return true }
        return effectiveCompletedMatchCount(historyCount: currentHistoryCount()) < demoMatchLimit
    }

    private func currentHistoryCount() -> Int {
        (try? repository.fetchMatchHistory().count) ?? 0
    }

    private func effectiveCompletedMatchCount(historyCount: Int) -> Int {
        max(userDefaults.integer(forKey: Keys.lifetimeCompletedMatchCount), historyCount)
    }

    /// Call after EVERY successful save of a completed match. `historyCountBeforeSave`
    /// is read before the save so the counter catches up with matches that
    /// predate it, and a delete followed by a new match keeps counting up
    /// rather than restarting from the (smaller) history.
    func recordCompletedMatchSaved(historyCountBeforeSave: Int) {
        let stored = userDefaults.integer(forKey: Keys.lifetimeCompletedMatchCount)
        userDefaults.set(max(stored, historyCountBeforeSave) + 1, forKey: Keys.lifetimeCompletedMatchCount)
        onDemoStateChanged?()
    }

    /// Quick Log's save, routed through the controller (instead of straight to
    /// the repository) so it counts toward the demo limit exactly like a
    /// finished live match.
    @discardableResult
    func saveQuickLoggedMatch(
        configuration: GameConfiguration,
        matchFormat: MatchFormat,
        teamAName: String,
        teamBName: String,
        gameScores: [(teamA: Int, teamB: Int)],
        teamAPlayers: [SavedPlayer] = [],
        teamBPlayers: [SavedPlayer] = [],
        completedAt: Date = Date()
    ) throws -> MatchRecord {
        let historyCountBeforeSave = currentHistoryCount()
        let record = try repository.saveQuickLoggedMatch(
            configuration: configuration,
            matchFormat: matchFormat,
            teamAName: teamAName,
            teamBName: teamBName,
            gameScores: gameScores,
            teamAPlayers: teamAPlayers,
            teamBPlayers: teamBPlayers,
            completedAt: completedAt
        )
        recordCompletedMatchSaved(historyCountBeforeSave: historyCountBeforeSave)
        return record
    }

    init(
        modelContext: ModelContext,
        userDefaults: UserDefaults = .standard,
        liveActivity: LiveActivityController = LiveActivityController(host: NoOpLiveActivityHost())
    ) {
        self.repository = MatchRepository(modelContext: modelContext)
        self.userDefaults = userDefaults
        self.liveActivity = liveActivity
        self.proUnlocked = userDefaults.bool(forKey: Keys.proEntitlementCache)
        resumeIfNeeded()
    }

    func resumeIfNeeded() {
        guard case .idle = lifecycleState else { return }
        guard let resumed = try? repository.loadInProgressMatch(proUnlocked: proUnlocked, demoPointCap: nil) else {
            // No match to resume: any Live Activity still showing is a stray
            // from a force quit between finishing a match and ending it.
            liveActivity.endAll()
            return
        }
        // A crash/relaunch during the coin-flip screen (staged, not yet
        // active) loses that staged setup — only an active match's snapshot
        // is ever persisted, same accepted trade-off as this feature's
        // design. The players ARE recovered (ids stored next to the names),
        // otherwise a match resumed after iOS killed the app between games
        // would be saved with no linked players and vanish from W/L, streaks,
        // chemistry and filters.
        let info = ActiveMatchInfo(
            match: resumed.match,
            startedAt: resumed.startedAt,
            matchID: resumed.matchID ?? UUID(),
            teamAName: userDefaults.string(forKey: Keys.activeTeamAName) ?? "Team A",
            teamBName: userDefaults.string(forKey: Keys.activeTeamBName) ?? "Team B",
            teamAPlayers: storedPlayers(refsKey: Keys.activeTeamAPlayers, idsKey: Keys.activeTeamAPlayerIDs),
            teamBPlayers: storedPlayers(refsKey: Keys.activeTeamBPlayers, idsKey: Keys.activeTeamBPlayerIDs)
        )
        lifecycleState = .active(info)
        gameCompletionDates = Array(repeating: nil, count: resumed.match.completedGames.count)
        restoreStartingSideOverrides()
        liveActivity.resume(attributes: liveActivityAttributes(for: info), state: .init(match: info.match))
        attachReplicatorToActiveMatch()
    }

    /// Carries on from the stored shared version and lets the Watch catch up;
    /// with none stored (a match from before mirroring) announces the match.
    /// Called when a match is resumed and again when the replicator is set,
    /// because the controller resumes inside `init`, before the app has one.
    private func attachReplicatorToActiveMatch() {
        guard let replicator, case .active(let info) = lifecycleState else { return }
        if let stored = replicator.restore(), stored.matchID == info.matchID {
            replicator.resend()
        } else {
            broadcastBegin(info)
        }
    }

    /// The players as saved with the match: references, or for a match saved
    /// before references existed, the saved players its ids still find.
    private func storedPlayers(refsKey: String, idsKey: String) -> [SyncedPlayerRef] {
        if let data = userDefaults.data(forKey: refsKey),
           let refs = try? JSONDecoder().decode([SyncedPlayerRef].self, from: data) {
            return refs
        }
        return playerRefs(for: storedPlayerIDs(forKey: idsKey))
    }

    private func playerRefs(for ids: [UUID]) -> [SyncedPlayerRef] {
        ((try? repository.fetchSavedPlayers(ids: ids)) ?? []).map { SyncedPlayerRef(savedPlayerID: $0.id, name: $0.name) }
    }

    private func storePlayers(_ refs: [SyncedPlayerRef], forKey key: String) {
        if let data = try? JSONEncoder().encode(refs) { userDefaults.set(data, forKey: key) }
    }

    /// Invalid strings are ignored. A player deleted since the match began is
    /// fine: `fetchSavedPlayers(ids:)` skips ids it cannot find.
    private func storedPlayerIDs(forKey key: String) -> [UUID] {
        (userDefaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:))
    }

    /// Whether `team`'s partners started `gameIndex` in the swapped order (Player 2
    /// on the right). Display-only: it never touches the match or its history.
    func startingSidesSwapped(for team: Team, gameIndex: Int) -> Bool {
        startingSideOverrides.isSwapped(for: team, gameIndex: gameIndex)
    }

    /// Records an explicit setting for `gameIndex` (`match.completedGames.count`
    /// is the current one). Later games without their own entry inherit it.
    /// Persisted right away like the active names, so a relaunch keeps it.
    func setStartingSidesSwapped(_ value: Bool, for team: Team, gameIndex: Int) {
        guard case .active = lifecycleState else { return }
        startingSideOverrides.set(value, for: team, gameIndex: gameIndex)
        persistStartingSideOverrides()
    }

    /// Positions exist only in doubles SIDE-OUT scoring: in rally scoring the
    /// serve changes on every point, so a team's score no longer decides who
    /// stands where. `false` also when there is no match.
    var showsPartnerPositions: Bool {
        guard let configuration = match?.configuration else { return false }
        return configuration.playMode == .doubles && configuration.scoringFormat == .sideOut
    }

    /// The partner positions to show for `team` right now, or nil (singles,
    /// rally, or a name that does not split into two).
    func partnerPositions(for team: Team) -> PartnerPositions? {
        guard showsPartnerPositions, let match else { return nil }
        let gameIndex = match.completedGames.count
        return PartnerPositions.make(
            teamName: team == .teamA ? teamAName : teamBName,
            score: match.currentGame.state.score(for: team),
            swapped: startingSidesSwapped(for: team, gameIndex: gameIndex)
        )
    }

    private func persistStartingSideOverrides() {
        for (team, key) in [
            (Team.teamA, Keys.activeTeamAStartingSidesSwapped),
            (Team.teamB, Keys.activeTeamBStartingSidesSwapped),
        ] {
            let stored = startingSideOverrides.stored(for: team)
            if stored.isEmpty {
                userDefaults.removeObject(forKey: key)
            } else {
                userDefaults.set(stored, forKey: key)
            }
        }
    }

    private func restoreStartingSideOverrides() {
        startingSideOverrides = StartingSideOverrides(
            teamA: userDefaults.dictionary(forKey: Keys.activeTeamAStartingSidesSwapped) as? [String: Bool] ?? [:],
            teamB: userDefaults.dictionary(forKey: Keys.activeTeamBStartingSidesSwapped) as? [String: Bool] ?? [:]
        )
    }

    private func clearStoredActiveMatchDetails() {
        // Also here (not only in the lifecycle methods): finish, cancel and the
        // test reset all come through this one place, so a setting can never
        // leak into the next match.
        startingSideOverrides = StartingSideOverrides()
        userDefaults.removeObject(forKey: Keys.activeTeamAStartingSidesSwapped)
        userDefaults.removeObject(forKey: Keys.activeTeamBStartingSidesSwapped)
        userDefaults.removeObject(forKey: Keys.activeTeamAName)
        userDefaults.removeObject(forKey: Keys.activeTeamBName)
        userDefaults.removeObject(forKey: Keys.activeTeamAPlayerIDs)
        userDefaults.removeObject(forKey: Keys.activeTeamBPlayerIDs)
        userDefaults.removeObject(forKey: Keys.activeTeamAPlayers)
        userDefaults.removeObject(forKey: Keys.activeTeamBPlayers)
    }

    /// Captures everything Setup decided except who serves first —
    /// `PickleballMatch` can't be created without that. `RootTabView` shows
    /// the coin-flip screen whenever `pendingMatchSetup` is non-nil; that
    /// screen calls `confirmFirstServe` once a result is in.
    func stageMatch(_ setup: PendingMatchSetup) {
        lifecycleState = .staged(setup)
    }

    /// Backs out of a staged (not-yet-flipped) match, e.g. the user wants
    /// to go back and change something in Setup. Nothing was ever
    /// persisted at this point, so this is a pure in-memory reset.
    func cancelPendingMatch() {
        guard case .staged(let setup) = lifecycleState else { return }
        lastCanceledSetup = setup
        lifecycleState = .idle
    }

    /// Turns a staged setup into a real, scoring `PickleballMatch` — called
    /// once the coin flip (or a manual "Team A/B Won Spin" override)
    /// determines who serves first. A no-op if nothing is staged.
    func confirmFirstServe(_ firstServingTeam: Team) {
        guard case .staged(let setup) = lifecycleState else { return }
        // A new match starts from the default positions, whatever the previous
        // one left behind.
        startingSideOverrides = StartingSideOverrides()
        persistStartingSideOverrides()
        userDefaults.set(setup.resolvedTeamAName, forKey: Keys.activeTeamAName)
        userDefaults.set(setup.resolvedTeamBName, forKey: Keys.activeTeamBName)
        userDefaults.set(setup.teamAPlayerIDs.map(\.uuidString), forKey: Keys.activeTeamAPlayerIDs)
        userDefaults.set(setup.teamBPlayerIDs.map(\.uuidString), forKey: Keys.activeTeamBPlayerIDs)
        let teamARefs = playerRefs(for: setup.teamAPlayerIDs)
        let teamBRefs = playerRefs(for: setup.teamBPlayerIDs)
        storePlayers(teamARefs, forKey: Keys.activeTeamAPlayers)
        storePlayers(teamBRefs, forKey: Keys.activeTeamBPlayers)

        let match = PickleballMatch(
            configuration: setup.configuration,
            matchFormat: setup.matchFormat,
            firstServingTeam: firstServingTeam,
            proUnlocked: proUnlocked,
            demoPointCap: nil
        )
        let info = ActiveMatchInfo(
            match: match,
            startedAt: Date(),
            matchID: UUID(),
            teamAName: setup.resolvedTeamAName,
            teamBName: setup.resolvedTeamBName,
            teamAPlayers: teamARefs,
            teamBPlayers: teamBRefs
        )
        lifecycleState = .active(info)
        gameCompletionDates = []
        persistSnapshot()
        liveActivity.begin(attributes: liveActivityAttributes(for: info), state: .init(match: match))
        broadcastBegin(info)
    }

    func recordPoint(for team: Team) {
        lastChangeWasRemote = false
        match?.recordPoint(for: team)
        syncGameCompletionDates()
        persistSnapshot()
        pushLiveActivityUpdate()
        broadcastChange()
    }

    func undo() {
        lastChangeWasRemote = false
        match?.undo()
        syncGameCompletionDates()
        persistSnapshot()
        pushLiveActivityUpdate()
        broadcastChange()
    }

    func correctScores(teamA: Int, teamB: Int) {
        lastChangeWasRemote = false
        match?.correctScores(teamA: teamA, teamB: teamB)
        syncGameCompletionDates()
        persistSnapshot()
        pushLiveActivityUpdate()
        broadcastChange()
    }

    @discardableResult
    func requestTimeout(for team: Team) -> Bool {
        guard let match else { return false }
        lastChangeWasRemote = false
        let started = match.requestTimeout(for: team)
        if started {
            persistSnapshot()
            broadcastChange()
        }
        return started
    }

    @discardableResult
    func finishMatch() throws -> MatchRecord {
        guard case .active(let info) = lifecycleState else {
            throw ActiveMatchControllerError.noActiveMatch
        }
        // A name typed on the Watch becomes a saved player here; a player
        // deleted since the match began stays deleted.
        let teamAPlayers = try repository.resolvePlayers(info.teamAPlayers)
        let teamBPlayers = try repository.resolvePlayers(info.teamBPlayers)
        let historyCountBeforeSave = currentHistoryCount()
        // Already there (the Watch saved the same match and it was imported):
        // the save returns that record, and it was counted when it was first saved.
        let alreadySaved = (try? repository.fetchMatchRecord(id: info.matchID)) != nil
        let record = try repository.saveCompletedMatch(
            info.match,
            teamAName: info.teamAName,
            teamBName: info.teamBName,
            startedAt: info.startedAt,
            teamAPlayers: teamAPlayers,
            teamBPlayers: teamBPlayers,
            gameCompletionDates: gameCompletionDates,
            id: info.matchID
        )
        if !alreadySaved { recordCompletedMatchSaved(historyCountBeforeSave: historyCountBeforeSave) }
        // Only after the save succeeded (it throws for a match that is not over,
        // so this is always a finished match): the final score lingers briefly,
        // since the system default would keep it on the Lock Screen for hours.
        liveActivity.end(
            finalState: .init(match: info.match),
            dismissal: .afterDelay(LiveActivityController.finishedDismissalDelay)
        )
        broadcastChange(phase: .ended)
        replicator?.stop()
        lifecycleState = .idle
        clearStoredActiveMatchDetails()
        return record
    }

    /// Discards the live match entirely — nothing is saved to history, and
    /// its persisted snapshot is cleared so a relaunch doesn't resurrect
    /// it. A no-op if there's no active match. The only way out of a match
    /// before `finishMatch()` is otherwise possible; unlike
    /// `cancelPendingMatch()` (which backs out of an undecided coin flip
    /// that was never persisted), this has to actively clear real,
    /// already-persisted progress.
    func cancelActiveMatch() {
        guard case .active(let info) = lifecycleState else { return }
        lastCanceledSetup = PendingMatchSetup(
            configuration: info.match.configuration,
            matchFormat: info.match.matchFormat,
            teamAName: info.teamAName,
            teamBName: info.teamBName,
            teamAPlayerIDs: info.teamAPlayerIDs,
            teamBPlayerIDs: info.teamBPlayerIDs
        )
        broadcastChange(phase: .cancelled)
        replicator?.stop()
        lifecycleState = .idle
        gameCompletionDates = []
        clearStoredActiveMatchDetails()
        try? repository.clearInProgressSnapshot()
        liveActivity.end(finalState: nil, dismissal: .immediate)
    }

    /// Test-only: discards any live/resumed match or staged-but-unflipped
    /// setup, plus any persisted snapshot, so a UI test starts from a
    /// guaranteed-clean slate regardless of what a previous run or app
    /// session left behind.
    func clearAnyInProgressMatchForTesting() {
        replicator?.stop()
        lifecycleState = .idle
        liveActivity.end(finalState: nil, dismissal: .immediate)
        clearStoredActiveMatchDetails()
        try? repository.clearInProgressSnapshot()
    }

    /// Test-only: wipes completed match history AND every saved player
    /// (including whichever one is "Me"), so both `canStartNewMatch`'s
    /// count against `demoMatchLimit` and the player roster/suggestion
    /// chips start from zero on every UI test run — regardless of what
    /// previous runs left in the real on-device store. Without clearing
    /// players too, a "Me" flag set by an earlier run could silently
    /// persist and make a later run's own "mark as Me" step a no-op.
    func clearAllMatchHistoryForTesting() {
        // The lifetime counter is part of the demo budget, so a clean slate
        // must reset it too.
        userDefaults.removeObject(forKey: Keys.lifetimeCompletedMatchCount)
        try? repository.deleteAllMatchHistory()
        try? repository.deleteAllSavedPlayers()
    }

    /// Called from `recordPoint`/`undo`/`correctScores` only — each of
    /// those can move `completedGames.count` by at most one in either
    /// direction, so a plain grow-by-one/shrink-by-one here is correct;
    /// it would NOT be correct if called from anywhere that could skip
    /// multiple games at once.
    private func syncGameCompletionDates() {
        guard let count = match?.completedGames.count else { return }
        if gameCompletionDates.count > count {
            gameCompletionDates.removeLast(gameCompletionDates.count - count)
        } else if gameCompletionDates.count < count {
            gameCompletionDates.append(contentsOf: Array(repeating: Date(), count: count - gameCompletionDates.count))
        }
    }

    private func liveActivityAttributes(for info: ActiveMatchInfo) -> PickleballActivityAttributes {
        PickleballActivityAttributes(match: info.match, teamAName: info.teamAName, teamBName: info.teamBName)
    }

    /// Same trigger points as `persistSnapshot()`; the Live Activity controller
    /// skips the push when nothing it shows changed (e.g. a timeout).
    private func pushLiveActivityUpdate() {
        guard case .active(let info) = lifecycleState else { return }
        liveActivity.update(.init(match: info.match))
    }

    // MARK: Live mirroring

    /// This phone's side of a mirrored match, set by the app. Without one the
    /// controller is standalone, exactly as before.
    var replicator: LiveMatchReplicator? {
        didSet { attachReplicatorToActiveMatch() }
    }
    /// A live match on the Watch that this phone may join; Home shows it with
    /// Follow and Not now. Nothing joins without `acceptFollow()`.
    private(set) var followOffer: LiveMatchState?
    /// Set when this phone's own change was replaced by the Watch's (both
    /// changed the match at once); the scoring screen shows it for a moment.
    private(set) var remoteChangeNote: String?
    /// True after a change that came from the Watch and until the next one made
    /// here, so a point scored on the Watch does not buzz the phone in a pocket.
    private(set) var lastChangeWasRemote = false
    private var declinedLiveMatchIDs: Set<UUID> = []
    /// Whether a match offered by the Watch is joined without asking (Settings,
    /// on by default). Never while a match is under way or being set up here:
    /// that one is not replaced without asking.
    var followsWatchMatchesAutomatically: @MainActor () -> Bool = { false }
    /// Called once per Watch match, when this phone first hears of it: followed
    /// (`true`) or offered (`false`). The app posts a notification when it is
    /// not on screen.
    var onWatchMatchAnnounced: (@MainActor (LiveMatchState, Bool) -> Void)?
    private var announcedLiveMatchIDs: Set<UUID> = []
    /// Follow was tapped in a notification for a match this launch has not
    /// heard of yet (the app was closed): it is joined when it arrives.
    private var pendingFollowMatchID: UUID?
    /// Changes whenever a prompt (Switch sides, Game Over) is dismissed on
    /// either device in the mirrored match; the scoring screen then asks
    /// `isAcknowledged` about the prompts it has.
    private(set) var liveAcknowledgements: Set<String> = []

    func clearRemoteChangeNote() {
        remoteChangeNote = nil
    }

    /// A prompt was dismissed on this phone: the Watch closes it too. Changes
    /// nothing in the match.
    func acknowledgePrompt(_ prompt: LivePrompt) {
        replicator?.acknowledge(prompt)
        liveAcknowledgements = replicator?.acknowledgements ?? []
    }

    /// Whether `prompt` was dismissed on either device since it was raised.
    func isAcknowledged(_ prompt: LivePrompt) -> Bool {
        replicator?.isAcknowledged(prompt) ?? false
    }

    /// A live match state arrived from the Watch (an immediate message, or the
    /// context it last kept).
    func receiveLive(_ incoming: LiveMatchState) {
        guard let replicator, !declinedLiveMatchIDs.contains(incoming.matchID) else { return }
        if followOffer?.matchID == incoming.matchID, incoming.phase != .live { followOffer = nil }
        switch replicator.receive(incoming) {
        case .ignored:
            break
        case .offerFollow(let state):
            followOffer = state
            handleOffer(state)
        case .apply(let state, let replacedMyChanges):
            applyRemote(state)
            if replacedMyChanges { remoteChangeNote = "Updated from the Watch" }
        }
        let acknowledged = replicator.acknowledgements
        if acknowledged != liveAcknowledgements { liveAcknowledgements = acknowledged }
    }

    /// Joins the offered match. A match already under way here (or a staged
    /// setup) is ended first; the screen asks before calling this.
    func acceptFollow() {
        guard let offer = followOffer else { return }
        followOffer = nil
        adopt(offer)
    }

    func declineFollow() {
        if let offer = followOffer { declinedLiveMatchIDs.insert(offer.matchID) }
        followOffer = nil
    }

    /// Follow from a notification: joins the match now, or as soon as it
    /// arrives if this launch has not heard of it yet.
    func requestFollow(matchID: UUID) {
        if followOffer?.matchID == matchID {
            acceptFollow()
        } else if activeMatchID != matchID {
            pendingFollowMatchID = matchID
        }
    }

    /// Not now from a notification.
    func declineFollow(matchID: UUID) {
        declinedLiveMatchIDs.insert(matchID)
        if followOffer?.matchID == matchID { followOffer = nil }
        if pendingFollowMatchID == matchID { pendingFollowMatchID = nil }
    }

    /// A match on the Watch this phone is not in: join it (asked for in a
    /// notification, or automatically when nothing is under way here), or leave
    /// it offered. Either way it is announced once, for the notification.
    private func handleOffer(_ state: LiveMatchState) {
        if pendingFollowMatchID == state.matchID {
            pendingFollowMatchID = nil
            acceptFollow()
            return
        }
        var isFree = false
        if case .idle = lifecycleState { isFree = true }
        let follows = isFree && followsWatchMatchesAutomatically()
        if follows { acceptFollow() }
        if announcedLiveMatchIDs.insert(state.matchID).inserted {
            onWatchMatchAnnounced?(state, follows)
        }
    }

    private func adopt(_ state: LiveMatchState) {
        switch lifecycleState {
        case .active: cancelActiveMatch()
        case .staged: cancelPendingMatch()
        case .idle: break
        }
        startingSideOverrides = StartingSideOverrides()
        persistStartingSideOverrides()
        let joined = PickleballMatch(resuming: state.snapshot, proUnlocked: proUnlocked, demoPointCap: nil)
        let info = ActiveMatchInfo(
            match: joined, startedAt: state.snapshot.startedAt, matchID: state.matchID,
            teamAName: state.teamAName, teamBName: state.teamBName,
            teamAPlayers: state.teamAPlayers, teamBPlayers: state.teamBPlayers
        )
        userDefaults.set(state.teamAName, forKey: Keys.activeTeamAName)
        userDefaults.set(state.teamBName, forKey: Keys.activeTeamBName)
        storePlayers(state.teamAPlayers, forKey: Keys.activeTeamAPlayers)
        storePlayers(state.teamBPlayers, forKey: Keys.activeTeamBPlayers)
        lifecycleState = .active(info)
        gameCompletionDates = Self.aligned(state.gameCompletionDates, to: joined.completedGames.count)
        lastChangeWasRemote = true
        persistSnapshot()
        liveActivity.begin(attributes: liveActivityAttributes(for: info), state: .init(match: joined))
        replicator?.follow(state)
        liveAcknowledgements = replicator?.acknowledgements ?? []
        onDemoStateChanged?()
    }

    /// Takes in the Watch's state of the match this phone is in, in place: the
    /// scoring screen keeps its sheets and prompts, and works out Game Over and
    /// Switch sides itself from the new state.
    private func applyRemote(_ state: LiveMatchState) {
        guard case .active(let info) = lifecycleState, state.matchID == info.matchID else { return }
        switch state.phase {
        case .ended:
            endRemotely(info, cancelled: false)
        case .cancelled:
            endRemotely(info, cancelled: true)
        case .live:
            guard info.match.apply(state.snapshot, proUnlocked: proUnlocked, demoPointCap: nil) else { return }
            lastChangeWasRemote = true
            gameCompletionDates = Self.aligned(state.gameCompletionDates, to: info.match.completedGames.count)
            persistSnapshot()
            pushLiveActivityUpdate()
        }
    }

    /// The Watch finished or cancelled the match. A finished one is not saved
    /// here: the device that finished it saved it, and the phone gets it through
    /// the Watch sync (recognised by its id).
    private func endRemotely(_ info: ActiveMatchInfo, cancelled: Bool) {
        replicator?.stop()
        lifecycleState = .idle
        gameCompletionDates = []
        clearStoredActiveMatchDetails()
        try? repository.clearInProgressSnapshot()
        if cancelled {
            liveActivity.end(finalState: nil, dismissal: .immediate)
        } else {
            liveActivity.end(
                finalState: .init(match: info.match),
                dismissal: .afterDelay(LiveActivityController.finishedDismissalDelay)
            )
        }
    }

    private static func aligned(_ dates: [Date?], to count: Int) -> [Date?] {
        if dates.count >= count { return Array(dates.prefix(count)) }
        return dates + Array(repeating: Date(), count: count - dates.count)
    }

    private func broadcastBegin(_ info: ActiveMatchInfo) {
        replicator?.begin(
            matchID: info.matchID,
            snapshot: info.match.snapshot(startedAt: info.startedAt, matchID: info.matchID),
            teamAName: info.teamAName, teamBName: info.teamBName,
            teamAPlayers: info.teamAPlayers, teamBPlayers: info.teamBPlayers,
            gameCompletionDates: gameCompletionDates
        )
    }

    private func broadcastChange(phase: LiveMatchPhase? = nil) {
        guard case .active(let info) = lifecycleState, let replicator else { return }
        replicator.localChange(
            snapshot: info.match.snapshot(startedAt: info.startedAt, matchID: info.matchID),
            gameCompletionDates: gameCompletionDates, phase: phase
        )
    }

    private func persistSnapshot() {
        guard case .active(let info) = lifecycleState else { return }
        try? repository.saveInProgressSnapshot(for: info.match, startedAt: info.startedAt, matchID: info.matchID)
    }
}

/// Which of a team's two partners started each game on the right, as explicit
/// per-game entries. Entries are kept even when the game number goes down (an
/// undo back into game N-1 must still find N-1's setting), and a game without
/// an entry inherits the nearest earlier game's, so a pair that stands in
/// swapped order keeps it across games.
struct StartingSideOverrides: Equatable {
    /// Game index (as a string, so the dictionary is a valid property list for
    /// UserDefaults) -> whether Player 2 starts on the right.
    private var teamA: [String: Bool]
    private var teamB: [String: Bool]

    init(teamA: [String: Bool] = [:], teamB: [String: Bool] = [:]) {
        self.teamA = teamA
        self.teamB = teamB
    }

    func isSwapped(for team: Team, gameIndex: Int) -> Bool {
        let entries = team == .teamA ? teamA : teamB
        let nearest = entries
            .compactMap { key, value in Int(key).map { ($0, value) } }
            .filter { $0.0 <= gameIndex }
            .max { $0.0 < $1.0 }
        return nearest?.1 ?? false
    }

    mutating func set(_ value: Bool, for team: Team, gameIndex: Int) {
        if team == .teamA {
            teamA[String(gameIndex)] = value
        } else {
            teamB[String(gameIndex)] = value
        }
    }

    func stored(for team: Team) -> [String: Bool] {
        team == .teamA ? teamA : teamB
    }
}
