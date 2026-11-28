import Foundation
import os
import Observation

/// One standalone match on one device, end to end: the engine, the local
/// crash-recovery snapshot, saving the finished match and queueing it for the
/// iPhone. Platform-neutral so the Watch app's views stay thin and every rule
/// here is covered by `swift test` instead of by tapping a simulator.
///
/// Mirrors what the iOS `ActiveMatchController` does around `PickleballMatch`
/// (snapshot after every mutation, live game completion dates) without the
/// phone-only parts (saved players, Live Activity, demo gate, correction).
/// A match in progress never leaves the device; only the finished match is
/// saved (and marked pending for the phone).
@MainActor
@Observable
public final class StandaloneMatchSession {
    public static let teamAName = "Team A"
    public static let teamBName = "Team B"

    /// What a tap did, so the UI can pick the haptic without re-deriving it.
    public enum PointOutcome: Equatable, Sendable {
        /// Nothing changed: no match, the match is over, a Game Over or
        /// side-switch notice is up, or the game just ended.
        case ignored
        case point
        /// Doubles side-out: Server 1 lost the rally, Server 2 is up.
        case secondServer
        /// The serve passed to the other team without a point.
        case sideOut
        case gameOver
        case matchOver
    }

    public struct GameSummary: Equatable, Sendable {
        public let gameNumber: Int
        public let winner: Team
        public let teamAScore: Int
        public let teamBScore: Int
        /// Who serves the next game (Rule 21.F.2: the team that did NOT serve
        /// first in this game); `nil` when this game decided the match.
        public let nextServingTeam: Team?

        public var winnerScore: Int { max(teamAScore, teamBScore) }
        public var loserScore: Int { min(teamAScore, teamBScore) }
    }

    public private(set) var match: PickleballMatch?
    /// A game just ended and the match goes on: the Game Over screen is up and
    /// scoring is held until `startNextGame()`. Deliberately false once the
    /// match itself is decided (`isMatchOver`).
    public private(set) var isGameOver = false
    /// Non-nil while the "Switch sides" notice is up; scoring is held until
    /// `acknowledgeSideSwitchNotice()` so a tap meant to dismiss it can't score.
    public private(set) var sideSwitchNotice: SideSwitchDirection?

    private let repository: MatchRepository
    private let pendingSync: PendingSyncStore
    /// The players of the match in progress, and of every saved match until the
    /// phone has it; read by the sync coordinator to build the payload.
    public let playersStore: WatchPlayersStore
    /// Matches this Watch has completed for life (the free-demo budget):
    /// +1 when a finished match is saved, -1 when its deciding point is undone.
    private let lifetimeCounter: WatchLifetimeCounter
    private let now: () -> Date

    private var startedAt = Date()
    /// Created when the match starts and kept through a relaunch; every save
    /// of the match uses it, so the phone can recognise a match it already has.
    public private(set) var matchID = UUID()
    /// The players of the match in progress (empty: default team names).
    private var players = WatchMatchPlayers.empty
    /// Positional with `match.completedGames`; `nil` for games finished before
    /// a relaunch (their wall-clock time was not captured by this session).
    private var gameCompletionDates: [Date?] = []
    private var sideSwitchTracker = SideSwitchPromptTracker()
    private var savedRecord: MatchRecord?
    /// A saved record whose deletion failed when the deciding point was undone.
    /// Kept (and kept in the pending queue) until a delete succeeds, which is
    /// retried at the next save, so a failure can never leave an orphan plus a
    /// second record for the same match.
    private var staleRecord: MatchRecord?
    /// Set when a save threw AFTER the record was stored (clearing the
    /// in-progress snapshot is its last step). The snapshot, one point short of
    /// the final score, is then still on disk; Done and abandon retry the clear,
    /// and a relaunch discards it (see `resumeIfNeeded`).
    private var snapshotNeedsClearing = false

    /// Called after "Done" has saved the match and returned to idle. The sync
    /// coordinator hooks in here: Done is the moment the finished match can no
    /// longer be undone, so it is the moment it may be sent to the iPhone.
    public var onFinishedMatchDismissed: (@MainActor () -> Void)?

    /// Follows the match's lifecycle for anything that must not be part of
    /// scoring (the Watch's workout): see `MatchLifecycleEvent`. Called after
    /// the state change, on the main actor; it must be quick, scoring waits
    /// for it.
    public var onLifecycleEvent: (@MainActor (MatchLifecycleEvent) -> Void)?

    /// The id of the finished match that is still on the match-over screen,
    /// where Undo can delete it. It must not be sent to the iPhone yet, or an
    /// undo after the send would leave the phone with a match that never
    /// finished (and the replayed one as a second match).
    public var undoableSavedMatchID: UUID? { savedRecord?.id }

    /// Every match id sync must leave alone for now: the undoable one, and a
    /// record whose delete failed after an undo (it is not a real match, and
    /// is deleted at the next save).
    public var heldBackMatchIDs: Set<UUID> {
        Set([savedRecord?.id, staleRecord?.id].compactMap { $0 })
    }

    /// Test seams. `deleteMatchRecord` defaults to the repository's delete;
    /// `saveFailureForTesting` makes the next save(s) throw.
    var deleteMatchRecord: (MatchRecord) throws -> Void
    var saveFailureForTesting: Error?
    /// Runs right before the repository save, after the id was queued.
    var beforeSaveForTesting: (() -> Void)?

    public init(
        repository: MatchRepository,
        pendingSync: PendingSyncStore = PendingSyncStore(),
        playersStore: WatchPlayersStore = WatchPlayersStore(),
        lifetimeCounter: WatchLifetimeCounter = WatchLifetimeCounter(),
        now: @escaping () -> Date = { Date() }
    ) {
        self.repository = repository
        self.pendingSync = pendingSync
        self.playersStore = playersStore
        self.lifetimeCounter = lifetimeCounter
        self.now = now
        self.deleteMatchRecord = { try repository.deleteMatch($0) }
    }

    // MARK: Derived state for the UI

    public var isActive: Bool { match != nil }
    public var isMatchOver: Bool { match?.isMatchOver ?? false }
    public var matchWinner: Team? { match?.matchWinner }
    public var canUndo: Bool {
        guard let match else { return false }
        return match.currentGame.canUndo || !match.completedGames.isEmpty
    }

    public var configuration: GameConfiguration? { match?.configuration }
    public var matchFormat: MatchFormat? { match?.matchFormat }

    public var servingTeam: Team { match?.currentGame.state.servingTeam ?? .teamA }
    public var serverNumber: ServerNumber { match?.currentGame.state.serverNumber ?? .one }

    public func score(for team: Team) -> Int {
        match?.currentGame.state.score(for: team) ?? 0
    }

    public func gamesWon(for team: Team) -> Int {
        match?.gamesWon(for: team) ?? 0
    }

    /// The side's players joined ("Mike & Sarah"), or the default name when
    /// none were chosen.
    public func teamName(for team: Team) -> String {
        players.teamName(for: team)
    }

    /// "Delon & Sarah win" (see `WatchMatchPlayers.winnerHeadline`).
    public func winnerHeadline(for team: Team) -> String {
        players.winnerHeadline(for: team)
    }

    /// Two named players on the side: a verb after the name is plural.
    public func isPair(_ team: Team) -> Bool {
        players.isPair(team)
    }

    /// `teamName` and its shorter forms, longest first (see
    /// `WatchMatchPlayers.teamNameVariants`).
    public func teamNameVariants(for team: Team) -> [String] {
        players.teamNameVariants(for: team)
    }

    /// Zero-based index of the game being played (the decided one once the
    /// match is over).
    public var currentGameIndex: Int {
        guard let match else { return 0 }
        return match.currentGameIsCounted ? max(0, match.completedGames.count - 1) : match.completedGames.count
    }

    public var lastCompletedGame: GameSummary? {
        guard let match, let game = match.completedGames.last else { return nil }
        // `gameWinner` is nil only for a legacy snapshot decided at a score the
        // strict rule no longer recognises; fall back to the higher score, as
        // `saveCompletedMatch` does.
        let winner = game.gameWinner
            ?? (game.state.teamAScore > game.state.teamBScore ? Team.teamA : Team.teamB)
        return GameSummary(
            gameNumber: match.completedGames.count,
            winner: winner,
            teamAScore: game.state.teamAScore,
            teamBScore: game.state.teamBScore,
            nextServingTeam: match.isMatchOver ? nil : game.initialServingTeam.opponent
        )
    }

    /// Final scores of every finished game, for the match-over screen.
    public var completedGameScores: [(teamA: Int, teamB: Int)] {
        (match?.completedGames ?? []).map { ($0.state.teamAScore, $0.state.teamBScore) }
    }

    /// The serving badge: "SERVER 1/2" only in doubles side-out (the one format
    /// with a server number worth showing), plain "SERVING" otherwise, `nil`
    /// for the receiving team or once the match is decided. Same wording as the
    /// iPhone's `ServingBadge`.
    public func servingCaption(for team: Team) -> String? {
        guard let match, !match.isMatchOver, team == servingTeam else { return nil }
        guard match.configuration.scoringFormat == .sideOut, match.configuration.playMode == .doubles else {
            return "SERVING"
        }
        return "SERVER \(serverNumber.rawValue)"
    }

    /// The call the server says before serving, written out: serving score,
    /// receiving score, server number ("7–5–2"). Only in doubles side-out (the
    /// one format with a third number), `nil` while a Game Over notice is up or
    /// once the match is decided. The serving team can be either zone, so the
    /// order here is what the player cannot read off the screen.
    public var scoreCall: String? {
        guard let numbers = scoreCallNumbers else { return nil }
        return "\(numbers.serving)–\(numbers.receiving)–\(numbers.server)"
    }

    /// The same call for VoiceOver, one number at a time.
    public var spokenScoreCall: String? {
        guard let numbers = scoreCallNumbers else { return nil }
        return "Score call, \(numbers.serving), \(numbers.receiving), server \(numbers.server)"
    }

    private var scoreCallNumbers: (serving: Int, receiving: Int, server: Int)? {
        guard let match, !isGameOver, !match.isMatchOver,
              match.configuration.scoringFormat == .sideOut, match.configuration.playMode == .doubles
        else { return nil }
        return (score(for: servingTeam), score(for: servingTeam.opponent), serverNumber.rawValue)
    }

    /// What a tap on this team's zone means, same wording as the iPhone's score
    /// card caption: in side-out scoring a tap on the receiving team is not a
    /// point but "second server" or "side out", which users otherwise tapped
    /// twice by mistake.
    public func tapCaption(for team: Team) -> String {
        guard let match, match.configuration.scoringFormat == .sideOut, team != servingTeam else {
            return "Tap to Score"
        }
        // Doubles Server 1 losing a rally hands the serve to Server 2 (same
        // team); anything else (singles, or Server 2) is a full side out.
        return match.configuration.playMode == .doubles && serverNumber == .one
            ? "Tap for 2nd Server" : "Tap for Side Out"
    }

    /// The VoiceOver label for a team's tap zone, e.g.
    /// "Team A, 7 points, serving, server 2".
    public func spokenSummary(for team: Team) -> String {
        let points = score(for: team)
        var parts = ["\(teamName(for: team)), \(points) \(points == 1 ? "point" : "points")"]
        if servingCaption(for: team) != nil {
            parts.append("serving")
            if let match, match.configuration.scoringFormat == .sideOut, match.configuration.playMode == .doubles {
                parts.append("server \(serverNumber.rawValue)")
            }
        }
        // Games won only where the format has games, mirroring the visible
        // "Games N" line.
        if let match, match.matchFormat != .bestOfOne {
            let won = gamesWon(for: team)
            parts.append(won == 0 ? "no games won" : "\(won) \(won == 1 ? "game" : "games") won")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Lifecycle

    /// Begins a fresh match (replacing any saved snapshot) once the coin flip
    /// has decided who serves first. `players` are cut to the configuration's
    /// play mode (one a side in singles, two in doubles) and remembered until
    /// the match has synced, since the saved record keeps only display names.
    public func start(
        configuration: GameConfiguration,
        format: MatchFormat,
        firstServingTeam: Team,
        players: WatchMatchPlayers = .empty
    ) {
        let newMatch = PickleballMatch(
            configuration: configuration,
            matchFormat: format,
            firstServingTeam: firstServingTeam,
            // The demo gate is a match-start decision handled elsewhere; a
            // started match is never capped mid-game.
            proUnlocked: true,
            demoPointCap: nil
        )
        match = newMatch
        self.players = players.sliced(for: configuration.playMode)
        playersStore.setCurrentMatchPlayers(self.players)
        startedAt = now()
        matchID = UUID()
        gameCompletionDates = []
        isGameOver = false
        sideSwitchNotice = nil
        savedRecord = nil
        sideSwitchTracker = SideSwitchPromptTracker()
        sideSwitchTracker.seed(completedGameFlags: [], currentGameFlag: false)
        persistSnapshot()
        onLifecycleEvent?(.started)
        broadcastBegin()
    }

    /// Restores a match interrupted by a relaunch or crash. Returns whether
    /// there was one. The engine state and the start time come from the
    /// snapshot, the players from the Watch's current-match store.
    @discardableResult
    public func resumeIfNeeded() -> Bool {
        guard match == nil else { return true }
        let loaded: ResumedMatch?
        do {
            loaded = try repository.loadInProgressMatch(proUnlocked: true, demoPointCap: nil)
        } catch {
            return false
        }
        guard let resumed = loaded else {
            // Nothing in progress, so a leftover player entry is stale (the
            // match was saved or abandoned right before the app went away).
            playersStore.clearCurrentMatchPlayers()
            return false
        }
        // A snapshot whose match is already saved (the save stored the record
        // but failed before clearing the snapshot) must not come back: replaying
        // its last point would save, count and send the same match a second time.
        // Snapshot and record carry the same start instant.
        if (try? repository.fetchMatchRecord(startedAt: resumed.startedAt)) != nil {
            try? repository.clearInProgressSnapshot()
            playersStore.clearCurrentMatchPlayers()
            return false
        }
        let restored = resumed.match
        match = restored
        players = (playersStore.currentMatchPlayers ?? .empty).sliced(for: restored.configuration.playMode)
        startedAt = resumed.startedAt
        matchID = resumed.matchID ?? UUID()
        gameCompletionDates = Array(repeating: nil, count: restored.completedGames.count)
        savedRecord = nil
        sideSwitchNotice = nil
        // A fresh game right after finished ones means the players were looking
        // at the Game Over screen (or just tapped Next Game): showing it again
        // is harmless and loses nothing.
        isGameOver = !restored.completedGames.isEmpty && !restored.currentGame.canUndo
        sideSwitchTracker = SideSwitchPromptTracker()
        sideSwitchTracker.seed(
            completedGameFlags: restored.completedGames.map(\.state.hasSideSwitched),
            currentGameFlag: restored.currentGame.state.hasSideSwitched
        )
        if let replicator {
            // Carry on from the stored shared version, and let the other device
            // catch up; with none stored (a match from before mirroring) announce it.
            if let stored = replicator.restore(), stored.matchID == matchID {
                replicator.resend()
            } else {
                broadcastBegin()
            }
        }
        return true
    }

    /// `afterUpdate` runs once the visible state has changed and BEFORE the
    /// slower snapshot write (JSON encode, fetch, delete, insert, save), so the
    /// caller can fire the haptic without waiting for the disk.
    @discardableResult
    public func recordPoint(for team: Team, afterUpdate: (PointOutcome) -> Void = { _ in }) -> PointOutcome {
        guard let match, !match.isMatchOver, !isGameOver, sideSwitchNotice == nil else { return .ignored }
        let before = match.currentGame.state
        let gamesBefore = match.completedGames.count

        match.recordPoint(for: team)
        syncGameCompletionDates()

        let outcome: PointOutcome
        if match.isMatchOver {
            outcome = .matchOver
        } else if match.completedGames.count > gamesBefore {
            isGameOver = true
            outcome = .gameOver
        } else {
            let after = match.currentGame.state
            if after.teamAScore != before.teamAScore || after.teamBScore != before.teamBScore {
                outcome = .point
            } else if after.servingTeam != before.servingTeam {
                outcome = .sideOut
            } else {
                outcome = .secondServer
            }
        }

        updateSideSwitchNotice()
        afterUpdate(outcome)
        if match.isMatchOver {
            onLifecycleEvent?(.decided)
            // Saved the moment it ends, not on "Done": the Watch app can be
            // suspended or killed on the match-over screen, and a snapshot of a
            // decided match is discarded on relaunch anyway, so none is written
            // for it. If this save fails the previous snapshot (one point
            // short) is still there to resume from, and Done retries the save.
            _ = try? saveIfNeeded()
        } else {
            persistSnapshot()
        }
        broadcastChange()
        return outcome
    }

    public func undo() {
        guard let match, canUndo else { return }
        let hadNotice = sideSwitchNotice != nil
        let wasMatchOver = match.isMatchOver
        sideSwitchNotice = nil
        isGameOver = false
        if savedRecord != nil { unsaveFinishedMatch() }

        match.undo()
        syncGameCompletionDates()

        if hadNotice {
            // The players never got to act on the pending notice, so what they
            // were last told is simply the court as it is now.
            sideSwitchTracker.resync(gameIndex: currentGameIndex, to: match.currentGame.state.hasSideSwitched)
        } else {
            updateSideSwitchNotice()
        }
        persistSnapshot()
        if wasMatchOver, !match.isMatchOver { onLifecycleEvent?(.reopened) }
        broadcastChange()
    }

    /// Leaves the Game Over screen for the next game (already created by the
    /// engine with the alternated first server).
    public func startNextGame() {
        if isGameOver, let match {
            // The other device closes its Game Over screen too.
            replicator?.acknowledge(.gameOver(gameNumber: match.completedGames.count))
        }
        isGameOver = false
        updateSideSwitchNotice()
    }

    public func acknowledgeSideSwitchNotice() {
        if let notice = sideSwitchNotice {
            // The other device closes the same notice.
            replicator?.acknowledge(.sideSwitch(gameIndex: currentGameIndex, direction: notice))
        }
        sideSwitchNotice = nil
    }

    // MARK: Finishing

    /// Saves the finished match to the local store (once) and queues it for the
    /// iPhone. Idempotent: the match is normally already saved when it ended, so
    /// this returns that record; it only saves if that automatic save failed.
    @discardableResult
    public func finish() throws -> MatchRecord {
        try saveIfNeeded()
    }

    /// The match-over screen's "Done": make sure the match is saved, then
    /// return to idle.
    public func dismissFinishedMatch() throws {
        let record = try saveIfNeeded()
        retrySnapshotClearIfNeeded()
        broadcastChange(phase: .ended)
        reset()
        onLifecycleEvent?(.finished(matchID: record.id))
        onFinishedMatchDismissed?()
    }

    /// Abandons without saving anything and drops the snapshot.
    public func abandon() {
        // A match that is already saved (and pending) is finished, not
        // abandoned: dropping the session state here would leave its record
        // queued with nobody to send it until the next launch. The screens
        // never offer this (End Match is on the scoring screen only), so this
        // makes the unreachable case safe instead of silent.
        if let saved = savedRecord {
            retrySnapshotClearIfNeeded()
            broadcastChange(phase: .ended)
            reset()
            onLifecycleEvent?(.finished(matchID: saved.id))
            onFinishedMatchDismissed?()
            return
        }
        try? repository.clearInProgressSnapshot()
        removeStaleRecord()
        broadcastChange(phase: .cancelled)
        reset()
        onLifecycleEvent?(.abandoned)
    }

    // MARK: Private

    private func retrySnapshotClearIfNeeded() {
        guard snapshotNeedsClearing else { return }
        if (try? repository.clearInProgressSnapshot()) != nil { snapshotNeedsClearing = false }
    }

    private func reset() {
        match = nil
        isGameOver = false
        sideSwitchNotice = nil
        gameCompletionDates = []
        savedRecord = nil
        players = .empty
        playersStore.clearCurrentMatchPlayers()
        replicator?.stop()
    }

    /// A match id leaves the pending queue (acknowledged by the phone elsewhere):
    /// its remembered players go with it.
    private func forgetPending(_ id: UUID) {
        pendingSync.confirmSynced(id)
        playersStore.removePlayers(forSavedMatch: id)
    }

    private func saveIfNeeded() throws -> MatchRecord {
        if let savedRecord { return savedRecord }
        guard let match else { throw MatchRepositoryError.matchNotOver }
        // Replace, never duplicate: a record whose delete failed earlier goes
        // first; if it still cannot be deleted the save fails (Done retries).
        if let stale = staleRecord {
            try deleteMatchRecord(stale)
            forgetPending(stale.id)
            staleRecord = nil
        }
        // Queued BEFORE the save, with the id the record will get: a crash
        // between the two leaves a pending id with no record (sync drops it),
        // whereas the other order could leave a saved match nobody sends.
        // The players are written first for the same reason: a pending id must
        // never be visible without them.
        let id = matchID
        playersStore.setPlayers(players, forSavedMatch: id)
        pendingSync.markPending(id)
        let record: MatchRecord
        do {
            beforeSaveForTesting?()
            if let saveFailureForTesting { throw saveFailureForTesting }
            record = try repository.saveCompletedMatch(
                match,
                teamAName: teamName(for: .teamA),
                teamBName: teamName(for: .teamB),
                startedAt: startedAt,
                completedAt: now(),
                gameCompletionDates: gameCompletionDates,
                id: id
            )
        } catch {
            // The save can fail AFTER the record was stored (clearing the
            // snapshot is its last step). Then the match exists: keep it queued
            // and use it, or a retry would save the same match a second time.
            guard let stored = try? repository.fetchMatchRecord(id: id) else {
                forgetPending(id)
                throw error
            }
            savedRecord = stored
            snapshotNeedsClearing = true
            lifetimeCounter.increment()
            return stored
        }
        savedRecord = record
        lifetimeCounter.increment()
        return record
    }

    /// Undoing the match-deciding point reopens the match, so the record saved
    /// when it ended must go (and leave the pending queue) or the same match
    /// would later be saved again with its real result.
    private func unsaveFinishedMatch() {
        guard let record = savedRecord else { return }
        savedRecord = nil
        // The match is open again, so it no longer counts toward the demo (the
        // replayed ending counts when it is saved); decided here, not on the
        // delete result, or a failed delete would count the match twice.
        lifetimeCounter.decrement()
        do {
            try deleteMatchRecord(record)
            forgetPending(record.id)
        } catch {
            // Keep it (and its pending id) for the retry at the next save.
            staleRecord = record
        }
    }

    /// Best effort when abandoning: a leftover stale record is removed if the
    /// store lets us; otherwise it stays queued rather than being forgotten.
    private func removeStaleRecord() {
        guard let stale = staleRecord else { return }
        if (try? deleteMatchRecord(stale)) != nil {
            forgetPending(stale.id)
            staleRecord = nil
        }
    }

    // MARK: Live mirroring

    /// This device's side of a mirrored match, set by the app. Without one the
    /// session is standalone, exactly as before.
    public var replicator: LiveMatchReplicator?
    /// A live match on the other device that this one may join; the screens
    /// show it with Follow and Not now. Nothing joins without `acceptFollow`.
    public private(set) var followOffer: LiveMatchState?
    /// Set when this device's own change was replaced by the other device's
    /// (both changed the match at once); the screen shows it for a moment.
    public private(set) var remoteChangeNote: String?
    private var declinedLiveMatchIDs: Set<UUID> = []

    public func clearRemoteChangeNote() {
        remoteChangeNote = nil
    }

    /// A live match state arrived from the other device (an immediate message,
    /// or the context it last kept).
    public func receiveLive(_ incoming: LiveMatchState) {
        guard let replicator, !declinedLiveMatchIDs.contains(incoming.matchID) else { return }
        if followOffer?.matchID == incoming.matchID, incoming.phase != .live { followOffer = nil }
        switch replicator.receive(incoming) {
        case .ignored:
            break
        case .offerFollow(let state):
            followOffer = state
        case .apply(let state, let replacedMyChanges):
            applyRemote(state)
            if replacedMyChanges { remoteChangeNote = "Updated from the iPhone" }
        }
        dismissAcknowledgedPrompts()
    }

    /// Closes a prompt that was already dismissed on the other device.
    private func dismissAcknowledgedPrompts() {
        guard let replicator, let match else { return }
        if let notice = sideSwitchNotice {
            let closed = replicator.isAcknowledged(.sideSwitch(gameIndex: currentGameIndex, direction: notice))
            Self.liveLog.info("live: switch notice game=\(self.currentGameIndex, privacy: .public) direction=\(String(describing: notice), privacy: .public) closedByOtherDevice=\(closed, privacy: .public) dismissals=\(replicator.acknowledgements.sorted().joined(separator: ","), privacy: .public) flagChangedAt=\(replicator.state?.sideFlagChangedAt ?? -1, privacy: .public)")
            if closed { sideSwitchNotice = nil }
        }
        if isGameOver, replicator.isAcknowledged(.gameOver(gameNumber: match.completedGames.count)) {
            isGameOver = false
        }
    }

    /// Joins the offered match. A match already under way here is ended first
    /// (the screen asks before calling this).
    public func acceptFollow() {
        guard let offer = followOffer else { return }
        followOffer = nil
        if isActive { abandon() }
        adopt(offer)
    }

    public func declineFollow() {
        if let offer = followOffer { declinedLiveMatchIDs.insert(offer.matchID) }
        followOffer = nil
    }

    private func adopt(_ state: LiveMatchState) {
        let joined = PickleballMatch(resuming: state.snapshot, proUnlocked: true, demoPointCap: nil)
        match = joined
        players = WatchMatchPlayers(teamA: state.teamAPlayers, teamB: state.teamBPlayers).sliced(for: joined.configuration.playMode)
        playersStore.setCurrentMatchPlayers(players)
        startedAt = state.snapshot.startedAt
        matchID = state.matchID
        gameCompletionDates = Self.aligned(state.gameCompletionDates, to: joined.completedGames.count, fill: now())
        savedRecord = nil
        sideSwitchNotice = nil
        isGameOver = Self.showsGameOver(joined)
        sideSwitchTracker = SideSwitchPromptTracker()
        sideSwitchTracker.seed(
            completedGameFlags: joined.completedGames.map(\.state.hasSideSwitched),
            currentGameFlag: joined.currentGame.state.hasSideSwitched
        )
        if !joined.isMatchOver { persistSnapshot() }
        replicator?.follow(state)
        onLifecycleEvent?(.started)
        if joined.isMatchOver { onLifecycleEvent?(.decided) }
    }

    /// Takes in the other device's state of the match this device is in. The
    /// prompts (Game Over, Switch sides) are this device's own: they are worked
    /// out from the new state, never copied, and dismissing one is not sent.
    private func applyRemote(_ state: LiveMatchState) {
        guard let match, state.matchID == matchID else { return }
        switch state.phase {
        case .ended:
            endRemotely(cancelled: false)
        case .cancelled:
            endRemotely(cancelled: true)
        case .live:
            let wasOver = match.isMatchOver
            let gamesBefore = match.completedGames.count
            guard match.apply(state.snapshot, proUnlocked: true, demoPointCap: nil) else { return }
            gameCompletionDates = Self.aligned(state.gameCompletionDates, to: match.completedGames.count, fill: now())
            if match.completedGames.count != gamesBefore {
                isGameOver = Self.showsGameOver(match)
            } else if match.currentGame.canUndo {
                isGameOver = false
            }
            sideSwitchNotice = nil
            updateSideSwitchNotice()
            if match.isMatchOver, !wasOver {
                onLifecycleEvent?(.decided)
            } else if !match.isMatchOver, wasOver {
                if savedRecord != nil { unsaveFinishedMatch() }
                onLifecycleEvent?(.reopened)
            }
            if !match.isMatchOver { persistSnapshot() }
        }
    }

    /// The other device finished or cancelled the match. Nothing is saved
    /// here for it: the device that finished it saved it. A copy this Watch
    /// already saved at the deciding point stays queued (the phone recognises
    /// the id), and a cancel removes it.
    private func endRemotely(cancelled: Bool) {
        let id = matchID
        if cancelled {
            if savedRecord != nil { unsaveFinishedMatch() }
            try? repository.clearInProgressSnapshot()
            removeStaleRecord()
            reset()
            onLifecycleEvent?(.abandoned)
        } else {
            let hadRecord = savedRecord != nil
            try? repository.clearInProgressSnapshot()
            reset()
            onLifecycleEvent?(.finished(matchID: id))
            if hadRecord { onFinishedMatchDismissed?() }
        }
    }

    /// The Game Over screen shows when a game just ended and nothing has been
    /// played in the next one: the same rule a relaunch uses.
    private static func showsGameOver(_ match: PickleballMatch) -> Bool {
        !match.isMatchOver && !match.completedGames.isEmpty && !match.currentGame.canUndo
    }

    private static func aligned(_ dates: [Date?], to count: Int, fill: Date) -> [Date?] {
        if dates.count >= count { return Array(dates.prefix(count)) }
        return dates + Array(repeating: fill, count: count - dates.count)
    }

    private func broadcastBegin() {
        guard let match, let replicator else { return }
        replicator.begin(
            matchID: matchID,
            snapshot: match.snapshot(startedAt: startedAt, matchID: matchID),
            teamAName: teamName(for: .teamA), teamBName: teamName(for: .teamB),
            teamAPlayers: players.teamA, teamBPlayers: players.teamB,
            gameCompletionDates: gameCompletionDates
        )
    }

    private func broadcastChange(phase: LiveMatchPhase? = nil) {
        guard let match, let replicator else { return }
        replicator.localChange(
            snapshot: match.snapshot(startedAt: startedAt, matchID: matchID),
            gameCompletionDates: gameCompletionDates, phase: phase
        )
    }

    private func updateSideSwitchNotice() {
        guard let match, !match.isMatchOver, !isGameOver else { return }
        let gameIndex = currentGameIndex
        // The mid-game end change applies only in the last game of the format
        // (Rule 21.B); between games teams always change ends (Rule 21.F.2),
        // which the Game Over screen says.
        guard match.matchFormat.isLastGame(index: gameIndex) else { return }
        if let direction = sideSwitchTracker.next(
            gameIndex: gameIndex, hasSwitched: match.currentGame.state.hasSideSwitched
        ) {
            sideSwitchNotice = direction
            Self.liveLog.info("live: switch notice raised game=\(gameIndex, privacy: .public) direction=\(String(describing: direction), privacy: .public) revision=\(self.replicator?.state?.version.revision ?? -1, privacy: .public) flagChangedAt=\(self.replicator?.state?.sideFlagChangedAt ?? -1, privacy: .public)")
        }
    }

    private static let liveLog = Logger(subsystem: "com.delonsampaio.ServerTwo", category: "LiveMirror")

    /// Same grow-by-one/shrink-by-one rule as the iOS controller: every
    /// mutation moves the completed-game count by at most one.
    private func syncGameCompletionDates() {
        guard let count = match?.completedGames.count else { return }
        if gameCompletionDates.count > count {
            gameCompletionDates.removeLast(gameCompletionDates.count - count)
        } else if gameCompletionDates.count < count {
            gameCompletionDates.append(contentsOf: Array(repeating: now(), count: count - gameCompletionDates.count))
        }
    }

    private func persistSnapshot() {
        guard let match else { return }
        try? repository.saveInProgressSnapshot(for: match, startedAt: startedAt, matchID: matchID)
    }
}
