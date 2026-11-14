import Foundation
import WatchConnectivity
import os
import PickleballKit

/// The real `WCSession` behind the Watch's sync coordinator: a thin shim, all
/// the decisions live in the tested `WatchSyncCoordinator`.
///
/// `nonisolated` on purpose (the target's default isolation is the main actor):
/// WatchConnectivity calls the delegate on a background queue, and the two
/// callbacks are handed to the main actor as `Sendable` values only (a match
/// id, or nothing), never the session or the raw dictionary.
nonisolated final class WatchSessionTransport: NSObject, WCSessionDelegate, WatchSyncTransport, Sendable {
    private struct Handlers: Sendable {
        let onActivated: @MainActor @Sendable () -> Void
        let onAcknowledged: @MainActor @Sendable (UUID) -> Void
        let onPhoneState: @MainActor @Sendable (PhoneStateContext) -> Void
    }

    private let handlers = OSAllocatedUnfairLock<Handlers?>(initialState: nil)
    private let log = Logger(subsystem: "com.delonsampaio.ServerTwo", category: "WatchSync")

    /// One line of WCSession state for the device log (read through Console),
    /// so a transfer that never arrives can be told apart from a session that
    /// never became usable. Cheap and only logged at events, never polled.
    private static func stateSummary() -> String {
        guard WCSession.isSupported() else { return "WCSession unsupported" }
        let session = WCSession.default
        return "activation=\(session.activationState.rawValue) companionInstalled=\(session.isCompanionAppInstalled) "
            + "reachable=\(session.isReachable) outstandingTransfers=\(session.outstandingUserInfoTransfers.count)"
    }

    // MARK: WatchSyncTransport

    var isActivated: Bool {
        WCSession.isSupported() && WCSession.default.activationState == .activated
    }

    func hasOutstandingTransfer(forMatchID id: UUID) -> Bool {
        guard WCSession.isSupported() else { return false }
        return WCSession.default.outstandingUserInfoTransfers.contains {
            SyncedMatchWire.matchID(in: $0.userInfo) == id
        }
    }

    func send(_ message: SyncedMatchMessage) {
        guard isActivated else {
            log.error("watch: match \(message.matchID.uuidString, privacy: .public) NOT queued, session not activated (\(Self.stateSummary(), privacy: .public))")
            return
        }
        // Queued by the system and delivered when the phone is reachable, even
        // after this app is suspended or relaunched.
        WCSession.default.transferUserInfo(message.userInfo)
        log.info("watch: queued match \(message.matchID.uuidString, privacy: .public) (\(Self.stateSummary(), privacy: .public))")
    }

    func start(
        onActivated: @escaping @MainActor @Sendable () -> Void,
        onAcknowledged: @escaping @MainActor @Sendable (UUID) -> Void,
        onPhoneState: @escaping @MainActor @Sendable (PhoneStateContext) -> Void
    ) {
        handlers.withLock {
            $0 = Handlers(onActivated: onActivated, onAcknowledged: onAcknowledged, onPhoneState: onPhoneState)
        }
        guard WCSession.isSupported() else { return }
        // Delegate first, then activate: callbacks that arrive during
        // activation must have somewhere to go.
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: What the Watch tells the phone

    /// The match the Watch is in, if any, kept here because a context replaces
    /// the previous one: every send has to carry the layout and the match
    /// together or one would erase the other.
    private static let liveMatch = OSAllocatedUnfairLock<LiveMatchState?>(initialState: nil)

    /// A live match the phone sent as an immediate message.
    private let liveMatchHandler = OSAllocatedUnfairLock<(@MainActor @Sendable (LiveMatchState) -> Void)?>(initialState: nil)

    func onLiveMatch(_ handler: @escaping @MainActor @Sendable (LiveMatchState) -> Void) {
        liveMatchHandler.withLock { $0 = handler }
    }

    /// Remembers the match this Watch is in (`nil` when none) and tells the phone.
    static func setLiveMatch(_ state: LiveMatchState?) {
        liveMatch.withLock { $0 = state }
        reportState()
    }

    /// Sends the match to the phone right now when it is reachable (the phone
    /// app is running); `reportState` carries it in the context as well, for a
    /// phone that is asleep or away.
    static func sendLiveMatchNow(_ state: LiveMatchState) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isReachable, let data = LiveMatchWire.encode(state) else { return }
        WCSession.default.sendMessage([LiveMatchWire.key: data], replyHandler: nil) { error in
            Logger(subsystem: "com.delonsampaio.ServerTwo", category: "WatchSync")
                .notice("watch: live match message not delivered: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Tells the phone which scoring layout this Watch uses and when it was
    /// chosen, and the match it is in. Called when the session activates, after
    /// the Rules > Layout picker changes, and whenever the live match changes.
    /// Only the latest value matters, which is what an application context is
    /// for; a failure is logged and the next call tries again.
    static func reportState() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let state = WatchStateContext(scoringLayout: ScoringLayoutPreference.choiceToReport(), liveMatch: liveMatch.withLock { $0 })
        let context = state.applicationContext
        guard !context.isEmpty else { return }
        do {
            try WCSession.default.updateApplicationContext(context)
        } catch {
            Logger(subsystem: "com.delonsampaio.ServerTwo", category: "WatchSync")
                .error("watch: reporting state failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: WCSessionDelegate

    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if let error { log.error("watch: WCSession activation failed: \(error.localizedDescription, privacy: .public)") }
        log.info("watch: activation finished (\(Self.stateSummary(), privacy: .public))")
        guard activationState == .activated, let handlers = handlers.withLock({ $0 }) else { return }
        // The phone's last pushed state (Pro flag, demo count) is kept by the
        // system for the next launch; apply it before anything else needs it.
        let lastState = PhoneStateContext(applicationContext: session.receivedApplicationContext)
        Task { @MainActor in
            if let lastState { handlers.onPhoneState(lastState) }
            handlers.onActivated()
        }
        // Tell the phone which scoring layout this Watch uses and any live match.
        Self.reportState()
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let state = PhoneStateContext(applicationContext: applicationContext)
        log.info("watch: received phone state pro=\(state?.proUnlocked.description ?? "unreadable", privacy: .public) count=\(state?.completedMatchCount ?? -1, privacy: .public)")
        guard let state, let handlers = handlers.withLock({ $0 }) else { return }
        Task { @MainActor in handlers.onPhoneState(state) }
    }

    /// A live match the phone sent because both apps were reachable.
    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let state = LiveMatchWire.decode(message[LiveMatchWire.key]),
              let handler = liveMatchHandler.withLock({ $0 }) else { return }
        Task { @MainActor in handler(state) }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        // Only the phone's acknowledgement matters; extract the id here, on the
        // delegate queue, and hand over just that.
        log.info("watch: received userInfo, ack=\(SyncedMatchWire.acknowledgedMatchID(in: userInfo)?.uuidString ?? "none", privacy: .public) (\(Self.stateSummary(), privacy: .public))")
        guard let id = SyncedMatchWire.acknowledgedMatchID(in: userInfo),
              let handlers = handlers.withLock({ $0 }) else { return }
        Task { @MainActor in handlers.onAcknowledged(id) }
    }

    func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        // A finished transfer is NOT an acknowledgement, so success changes
        // nothing; on failure the id simply stays pending and is queued again
        // at the next launch or Done.
        let id = SyncedMatchWire.matchID(in: userInfoTransfer.userInfo)?.uuidString ?? "unknown"
        if let error {
            log.error("watch: transfer of \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public) (\(Self.stateSummary(), privacy: .public))")
        } else {
            log.info("watch: transfer of \(id, privacy: .public) finished, awaiting the phone's acknowledgement (\(Self.stateSummary(), privacy: .public))")
        }
    }
}
