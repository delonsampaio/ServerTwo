import Foundation
import os

/// The state of the mirrored match this device is in, kept across a relaunch so
/// the revision carries on instead of starting again at 1 (which would let a
/// stale state from the other device overwrite what was scored here meanwhile).
public struct LiveMatchStateStore: Sendable {
    public static let defaultsKey = "liveMatchState"

    private let suiteName: String?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var userDefaults: UserDefaults {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    public func load() -> LiveMatchState? {
        userDefaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode(LiveMatchState.self, from: $0) }
    }

    public func save(_ state: LiveMatchState) {
        if let data = try? JSONEncoder().encode(state) { userDefaults.set(data, forKey: Self.defaultsKey) }
    }

    public func clear() {
        userDefaults.removeObject(forKey: Self.defaultsKey)
    }
}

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
    public private(set) var state: LiveMatchState? {
        didSet {
            guard let store else { return }
            if let state { store.save(state) } else { store.clear() }
        }
    }

    private let deviceID: UUID
    private let ended: EndedMatchIDStore
    private let store: LiveMatchStateStore?
    private let send: (LiveMatchState) -> Void

    public init(
        deviceID: UUID,
        ended: EndedMatchIDStore,
        store: LiveMatchStateStore? = nil,
        send: @escaping (LiveMatchState) -> Void
    ) {
        self.deviceID = deviceID
        self.ended = ended
        self.store = store
        self.send = send
    }

    /// This install's id for ordering two devices' changes: made once, kept.
    public nonisolated static func deviceID(userDefaults: UserDefaults = .standard) -> UUID {
        let key = "liveMatchDeviceID"
        if let stored = userDefaults.string(forKey: key).flatMap(UUID.init(uuidString:)) { return stored }
        let made = UUID()
        userDefaults.set(made.uuidString, forKey: key)
        return made
    }

    /// After a relaunch: picks up the stored state (sending nothing) and
    /// returns it. Call `resend()` to let the other device catch up.
    @discardableResult
    public func restore() -> LiveMatchState? {
        let stored = store?.load()
        if let stored { state = stored }
        return stored
    }

    /// Sends the current state again, for a device that was away.
    public func resend() {
        if let state { send(state) }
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

    /// Every prompt dismissed on either device in this match.
    public var acknowledgements: Set<String> { state?.acknowledged ?? [] }

    /// A prompt was dismissed here: the other device closes it too. Not a
    /// change to the match, so the version stays the same. Nothing is sent when
    /// it is already dismissed (since it was last raised).
    public func acknowledge(_ prompt: LivePrompt) {
        guard var current = state, !current.isAcknowledged(prompt) else { return }
        current.acknowledgements = current.acknowledged.union([current.acknowledgementKey(for: prompt)])
        state = current
        Self.log.info("live: dismissed \(current.acknowledgementKey(for: prompt), privacy: .public), sending")
        send(current)
    }

    /// Whether `prompt` was dismissed on either device since it was raised.
    public func isAcknowledged(_ prompt: LivePrompt) -> Bool {
        state?.isAcknowledged(prompt) ?? false
    }

    private static let log = Logger(subsystem: "com.delonsampaio.ServerTwo", category: "LiveMirror")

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
            // Dismissed prompts from both sides are kept whatever the version says.
            let merged = local.acknowledged.union(incoming.acknowledged)
            if merged != local.acknowledged {
                var updated = local
                updated.acknowledgements = merged
                state = updated
                Self.log.info("live: received dismissals \(merged.subtracting(local.acknowledged).sorted().joined(separator: ","), privacy: .public)")
            }
            var accepted = incoming
            accepted.acknowledgements = merged.isEmpty ? nil : merged
            switch LiveMatchState.decide(incoming: incoming, local: local) {
            case .ignore:
                return .ignored
            case .sendMine:
                if let state { send(state) }
                return .ignored
            case .apply:
                accept(accepted)
                return .apply(accepted, replacedMyChanges: false)
            case .applyReplacingMyChanges:
                accept(accepted)
                return .apply(accepted, replacedMyChanges: true)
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
