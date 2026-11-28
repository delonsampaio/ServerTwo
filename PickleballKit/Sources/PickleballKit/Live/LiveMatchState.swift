import Foundation
import os

/// Orders two states of one live match: by revision, then by device id so two
/// devices that changed the match at the same moment still agree on a winner.
public struct StateVersion: Codable, Equatable, Comparable, Sendable {
    public var revision: Int
    public var deviceID: UUID

    public init(revision: Int, deviceID: UUID) {
        self.revision = revision
        self.deviceID = deviceID
    }

    public static func < (lhs: StateVersion, rhs: StateVersion) -> Bool {
        lhs.revision != rhs.revision ? lhs.revision < rhs.revision : lhs.deviceID.uuidString < rhs.deviceID.uuidString
    }
}

public enum LiveMatchPhase: String, Codable, Sendable {
    case live
    /// Finished and saved. Sent as a state of its own so a device that comes
    /// back later learns the match is over instead of following a stale copy.
    case ended
    case cancelled
}

/// What the other device does with a received state.
public enum LiveStateDecision: Equatable, Sendable {
    /// Nothing to do: the same state again, another match, or one from an app
    /// version this device does not understand.
    case ignore
    /// The next step (or a catch-up) from the other device: take it quietly.
    case apply
    /// Both devices changed the match from the same point and the other one
    /// wins: take it and tell the person that this device's change was replaced.
    case applyReplacingMyChanges
    /// The other device is behind: send it this device's state.
    case sendMine
}

/// One live match as two devices share it: the engine's snapshot, who is
/// playing, and a version. Everything else (which screen shows, which prompt
/// was dismissed) stays on each device.
///
/// Only a change to the match itself (a point, undo, correction, timeout, the
/// start, the end) makes a new version. Taking in a received state never does,
/// so two devices cannot keep answering each other.
public struct LiveMatchState: Codable, Equatable, Sendable {
    /// Raise when the shape changes in a way an older app cannot read; such a
    /// state is ignored instead of misread.
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    /// Created when the match starts, used by every save of it.
    public var matchID: UUID
    public var phase: LiveMatchPhase
    public var snapshot: MatchSnapshot
    public var teamAName: String
    public var teamBName: String
    public var teamAPlayers: [SyncedPlayerRef]
    public var teamBPlayers: [SyncedPlayerRef]
    /// When each completed game ended, index-aligned with the snapshot's games.
    public var gameCompletionDates: [Date?]
    public var version: StateVersion
    /// The revision the author's change was made on top of: a state built on
    /// the one the other device holds is a normal next step, any other is a
    /// change made from a different point.
    public var baseRevision: Int
    /// Prompts someone has dismissed on either device (`LivePrompt` keys with
    /// the revision they were dismissed at), so the other device closes the same prompt. Only ever grows, and
    /// both devices keep every key they hear of, so it needs no version: it is
    /// not a change to the match. Optional so a state from before it existed
    /// still reads.
    public var acknowledgements: Set<String>?

    public var acknowledged: Set<String> { acknowledgements ?? [] }
    /// The revision at which the current game's side-switch flag (or the game
    /// itself) last changed, and the one at which the number of completed games
    /// last changed. A dismissal counts only for a prompt raised at or before
    /// the revision it was made at, so crossing 6 again after an undo, or
    /// replaying a game-ending point, needs a new dismissal. Optional so a
    /// state from before they existed still reads.
    public var sideFlagChangedAt: Int?
    public var gameCountChangedAt: Int?

    /// The first state of a match.
    public init(
        matchID: UUID,
        snapshot: MatchSnapshot,
        teamAName: String,
        teamBName: String,
        teamAPlayers: [SyncedPlayerRef],
        teamBPlayers: [SyncedPlayerRef],
        gameCompletionDates: [Date?],
        deviceID: UUID
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.matchID = matchID
        self.phase = .live
        self.snapshot = snapshot
        self.teamAName = teamAName
        self.teamBName = teamBName
        self.teamAPlayers = teamAPlayers
        self.teamBPlayers = teamBPlayers
        self.gameCompletionDates = gameCompletionDates
        self.version = StateVersion(revision: 1, deviceID: deviceID)
        self.baseRevision = 0
        self.sideFlagChangedAt = 1
        self.gameCountChangedAt = 1
    }

    /// The state after a change made on `deviceID`, built on this one.
    public func advanced(
        deviceID: UUID,
        snapshot: MatchSnapshot,
        gameCompletionDates: [Date?],
        phase: LiveMatchPhase? = nil
    ) -> LiveMatchState {
        var next = self
        next.snapshot = snapshot
        next.gameCompletionDates = gameCompletionDates
        next.phase = phase ?? self.phase
        next.version = StateVersion(revision: version.revision + 1, deviceID: deviceID)
        next.baseRevision = version.revision
        if snapshot.completedGames.count != self.snapshot.completedGames.count {
            next.gameCountChangedAt = next.version.revision
            next.sideFlagChangedAt = next.version.revision
        } else if snapshot.currentGame.state.hasSideSwitched != self.snapshot.currentGame.state.hasSideSwitched {
            next.sideFlagChangedAt = next.version.revision
        }
        return next
    }

    /// Whether `prompt` was dismissed on either device since it was raised.
    public func isAcknowledged(_ prompt: LivePrompt) -> Bool {
        let since = prompt.isSideSwitch ? (sideFlagChangedAt ?? 0) : (gameCountChangedAt ?? 0)
        let prefix = prompt.keyPrefix
        return acknowledged.contains { key in
            guard key.hasPrefix(prefix), let revision = Int(key.dropFirst(prefix.count)) else { return false }
            return revision >= since
        }
    }

    /// The key recording that `prompt` was dismissed now.
    func acknowledgementKey(for prompt: LivePrompt) -> String {
        prompt.keyPrefix + String(version.revision)
    }

    /// What this device does with `incoming` while it holds `local` for the
    /// same match.
    public static func decide(incoming: LiveMatchState, local: LiveMatchState) -> LiveStateDecision {
        guard incoming.schemaVersion <= currentSchemaVersion, incoming.matchID == local.matchID else { return .ignore }
        if incoming.version == local.version { return .ignore }
        if incoming.version < local.version { return .sendMine }
        // Newer. If this device has moved past the revision the other one built
        // on, its own change is being replaced.
        return local.version.revision > incoming.baseRevision ? .applyReplacingMyChanges : .apply
    }

    /// Whether a device that is not in this match should offer to follow it.
    public static func shouldOfferFollow(_ incoming: LiveMatchState, ended: EndedMatchIDStore) -> Bool {
        incoming.schemaVersion <= currentSchemaVersion
            && incoming.phase == .live
            && !ended.contains(incoming.matchID)
    }
}

/// The matches that ended or were cancelled on this device. WatchConnectivity
/// keeps the other device's last state and hands it over again at the next
/// launch, so without this a finished match would be offered for following
/// again. Short on purpose: it only has to outlive a stale cached state.
public struct EndedMatchIDStore: Sendable {
    public static let defaultsKey = "endedLiveMatchIDs"
    public static let capacity = 20
    private static let lock = OSAllocatedUnfairLock()

    private let suiteName: String?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var userDefaults: UserDefaults {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    /// Oldest first.
    public var ids: [UUID] {
        Self.lock.withLock { read() }
    }

    public func contains(_ id: UUID) -> Bool {
        ids.contains(id)
    }

    public func insert(_ id: UUID) {
        Self.lock.withLock {
            var ids = read()
            guard !ids.contains(id) else { return }
            ids.append(id)
            if ids.count > Self.capacity { ids.removeFirst(ids.count - Self.capacity) }
            userDefaults.set(ids.map(\.uuidString), forKey: Self.defaultsKey)
        }
    }

    private func read() -> [UUID] {
        (userDefaults.stringArray(forKey: Self.defaultsKey) ?? []).compactMap(UUID.init(uuidString:))
    }
}

/// How a `LiveMatchState` travels inside an application context: JSON `Data`
/// (a property-list type) under one key.
public enum LiveMatchWire {
    public static let key = "liveMatch"

    public static func encode(_ state: LiveMatchState) -> Data? {
        try? JSONEncoder().encode(state)
    }

    /// `nil` when absent or unreadable: the rest of the context still counts.
    public static func decode(_ value: Any?) -> LiveMatchState? {
        (value as? Data).flatMap { try? JSONDecoder().decode(LiveMatchState.self, from: $0) }
    }
}

/// What the Watch tells the phone (`updateApplicationContext` from the Watch):
/// its scoring layout and, while it is in a mirrored match, that match. One
/// dictionary per direction means every send carries both, or one would erase
/// the other.
public struct WatchStateContext: Equatable, Sendable {
    public let scoringLayout: ScoringLayoutChoice?
    public let liveMatch: LiveMatchState?

    public init(scoringLayout: ScoringLayoutChoice?, liveMatch: LiveMatchState?) {
        self.scoringLayout = scoringLayout
        self.liveMatch = liveMatch
    }

    public var applicationContext: [String: Any] {
        var context: [String: Any] = scoringLayout?.wire ?? [:]
        if let liveMatch, let data = LiveMatchWire.encode(liveMatch) {
            context[LiveMatchWire.key] = data
        }
        return context
    }

    /// `nil` for a dictionary with neither a readable layout nor a live match.
    /// An older Watch build sends only the layout's own keys, which still reads.
    public init?(applicationContext: [String: Any]) {
        let layout = ScoringLayoutChoice(wire: applicationContext)
        let live = LiveMatchWire.decode(applicationContext[LiveMatchWire.key])
        guard layout != nil || live != nil else { return nil }
        self.init(scoringLayout: layout, liveMatch: live)
    }
}

/// A prompt both devices show for the same moment of the match: dismissing it
/// on one closes it on the other.
public enum LivePrompt: Equatable, Hashable, Sendable {
    /// "Switch sides" (or "Switch back") in the game at `gameIndex`.
    case sideSwitch(gameIndex: Int, direction: SideSwitchDirection)
    /// The Game Over screen after game `gameNumber` (1-based: the number of
    /// completed games at that moment).
    case gameOver(gameNumber: Int)

    var isSideSwitch: Bool {
        if case .sideSwitch = self { return true }
        return false
    }

    /// Followed by the revision the dismissal was made at.
    var keyPrefix: String {
        switch self {
        case let .sideSwitch(gameIndex, direction):
            "switch:\(gameIndex):\(direction == .switchSides ? "sides" : "back")@"
        case let .gameOver(gameNumber):
            "gameover:\(gameNumber)@"
        }
    }
}
