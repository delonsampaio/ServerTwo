import Foundation

/// One device's side of a mirrored match: it holds the last shared state,
/// makes the next one when a change happens here, and decides what to do with
/// a state that arrives. It knows nothing about screens or transports (a
/// closure sends), so two of them can be wired together in a test.
///
/// Rules (see the live-mirroring spec):
/// - Only `begin` and `localChange` make a new version and send. Taking in a
///   received state (`receive`, `follow`) never does, so devices cannot echo.
/// - A received state for a match this device is not in is only an offer;
///   nothing joins without `follow`.
/// - An ended or cancelled match is remembered, so an old cached state of it
///   is never offered again.
@MainActor
public final class LiveMatchReplicator {
    /// What the caller should do with a received state.
    public enum Reaction: Equatable {
        case ignored
        /// A live match on the other device: ask whether to follow it.
        case offerFollow(LiveMatchState)
        /// Take this state into the local match. `replacedMyChanges` is true when
        /// this device had changed the match too and lost, so the person is told.
        case apply(LiveMatchState, replacedMyChanges: Bool)
    }

    /// The last state this device made or accepted; `nil` when not in a mirrored match.
    public private(set) var state: LiveMatchState?

    private let deviceID: UUID
    private let ended: EndedMatchIDStore
    private let send: (LiveMatchState) -> Void

    public init(deviceID: UUID, ended: EndedMatchIDStore, send: @escaping (LiveMatchState) -> Void) {
        self.deviceID = deviceID
        self.ended = ended
        self.send = send
    }

    /// A match starts here: its first state is sent.
    @discardableResult
    public func begin(
        matchID: UUID,
        snapshot: MatchSnapshot,
        teamAName: String,
        teamBName: String,
        teamAPlayers: [SyncedPlayerRef],
        teamBPlayers: [SyncedPlayerRef],
        gameCompletionDates: [Date?]
    ) -> LiveMatchState {
        let first = LiveMatchState(
            matchID: matchID, snapshot: snapshot, teamAName: teamAName, teamBName: teamBName,
            teamAPlayers: teamAPlayers, teamBPlayers: teamBPlayers,
            gameCompletionDates: gameCompletionDates, deviceID: deviceID
        )
        state = first
        send(first)
        return first
    }

    /// The match changed here (a point, undo, correction, timeout, or its end:
    /// pass `phase`). Returns the new state, or `nil` when there is no match.
    @discardableResult
    public func localChange(
        snapshot: MatchSnapshot, gameCompletionDates: [Date?], phase: LiveMatchPhase? = nil
    ) -> LiveMatchState? {
        guard let current = state else { return nil }
        let next = current.advanced(deviceID: deviceID, snapshot: snapshot, gameCompletionDates: gameCompletionDates, phase: phase)
        state = next
        if next.phase != .live { ended.insert(next.matchID) }
        send(next)
        return next
    }

    /// Joins the other device's match: adopts its state as is, sends nothing.
    public func follow(_ incoming: LiveMatchState) {
        state = incoming
    }

    /// Leaves the match (it ended, or this device no longer follows it).
    public func stop() {
        state = nil
    }

    public func receive(_ incoming: LiveMatchState) -> Reaction {
        guard incoming.schemaVersion <= LiveMatchState.currentSchemaVersion else { return .ignored }

        if let local = state, local.matchID == incoming.matchID {
            switch LiveMatchState.decide(incoming: incoming, local: local) {
            case .ignore:
                return .ignored
            case .sendMine:
                send(local)
                return .ignored
            case .apply:
                accept(incoming)
                return .apply(incoming, replacedMyChanges: false)
            case .applyReplacingMyChanges:
                accept(incoming)
                return .apply(incoming, replacedMyChanges: true)
            }
        }

        // Not in this match (not in any, or in another one): only an offer.
        return LiveMatchState.shouldOfferFollow(incoming, ended: ended) ? .offerFollow(incoming) : .ignored
    }

    private func accept(_ incoming: LiveMatchState) {
        state = incoming
        if incoming.phase != .live { ended.insert(incoming.matchID) }
    }
}
