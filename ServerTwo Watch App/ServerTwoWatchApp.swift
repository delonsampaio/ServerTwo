import SwiftUI
import SwiftData
import PickleballKit

@main
struct ServerTwoWatchApp: App {
    @State private var session: StandaloneMatchSession
    /// Held for the app's lifetime: the repository's context belongs to it.
    /// Nothing in the views uses SwiftData directly, so there is no
    /// `.modelContainer` modifier.
    private let modelContainer: ModelContainer
    private let initialFlow: WatchFlow
    /// Held for the app's lifetime: it owns the WCSession delegate, which must
    /// exist from launch so a queued acknowledgement is not dropped.
    private let syncCoordinator: WatchSyncCoordinator
    private let access: WatchAccess
    /// The players the phone told this Watch about, and the last selection.
    private let directory: WatchPlayerDirectory
    private let initialPlayers: LastUsedPlayers
    /// Held for the app's lifetime: it follows the session's lifecycle events.
    private let workout: WorkoutController

    init() {
        var flow = WatchFlow()
        let container = Self.makeContainer()
        let repository = MatchRepository(modelContext: ModelContext(container))
        var pendingSync = PendingSyncStore()
        var playersStore = WatchPlayersStore()

        #if DEBUG
        // Screenshot/demo launches must not touch the real store or the real
        // pending-sync queue, so they get an in-memory store and a throwaway
        // defaults suite.
        let demo = WatchDemo(arguments: ProcessInfo.processInfo.arguments)
        if demo != nil {
            // Every demo launch starts clean: leftovers (a counted demo match,
            // pending ids, a cached phone state) would change what Home shows.
            UserDefaults(suiteName: "WatchDemo")?.removePersistentDomain(forName: "WatchDemo")
            pendingSync = PendingSyncStore(suiteName: "WatchDemo")
            playersStore = WatchPlayersStore(suiteName: "WatchDemo")
        }
        // Standard defaults in the real app; a throwaway suite for demos.
        let counterSuite: String? = demo != nil ? "WatchDemo" : nil
        #endif

        let session: StandaloneMatchSession
        var syncRepository = repository
        // This Watch's side of a mirrored match: every state it makes goes to the
        // phone straight away when reachable, and into the context the phone
        // reads at its next launch.
        let makeReplicator = {
            LiveMatchReplicator(
                deviceID: LiveMatchReplicator.deviceID(),
                ended: EndedMatchIDStore(),
                store: LiveMatchStateStore(),
                send: { state in
                    WatchSessionTransport.sendLiveMatchNow(state)
                    WatchSessionTransport.setLiveMatch(state)
                }
            )
        }
        #if DEBUG
        if demo != nil, let memory = try? PersistenceContainer.makeInMemoryContainer() {
            syncRepository = MatchRepository(modelContext: ModelContext(memory))
            session = StandaloneMatchSession(
                repository: syncRepository, pendingSync: pendingSync, playersStore: playersStore,
                lifetimeCounter: WatchLifetimeCounter(suiteName: counterSuite)
            )
            flow = demo?.apply(to: session) ?? WatchFlow()
        } else {
            session = StandaloneMatchSession(
                repository: repository, pendingSync: pendingSync, playersStore: playersStore,
                lifetimeCounter: WatchLifetimeCounter(suiteName: counterSuite)
            )
            session.replicator = makeReplicator()
            session.resumeIfNeeded()
        }
        #else
        session = StandaloneMatchSession(
            repository: repository, pendingSync: pendingSync, lifetimeCounter: WatchLifetimeCounter()
        )
        session.replicator = makeReplicator()
        // A match interrupted by a crash or a relaunch comes straight back.
        session.resumeIfNeeded()
        #endif

        // The workout follows the match; demo and automation launches get a
        // no-op backend so no Health prompt or workout comes from a scripted
        // match.
        let workoutBackend: any WorkoutBackend
        #if DEBUG
        let scripted = demo != nil || ProcessInfo.processInfo.arguments.contains("-Debug-WatchAutoSyncMatch")
        workoutBackend = scripted ? NoOpWorkoutBackend() : HealthKitWorkoutBackend()
        #else
        workoutBackend = HealthKitWorkoutBackend()
        #endif
        let workout = WorkoutController(backend: workoutBackend)
        session.onLifecycleEvent = { workout.handle($0) }
        // A workout HealthKit kept across a relaunch is reconciled with the
        // match that `resumeIfNeeded` just brought back (or its absence).
        let matchIsActive = session.isActive
        Task { await workout.recoverAtLaunch(matchIsActive: matchIsActive) }

        // The sync repository is the one the session saves through, so a
        // delete after an acknowledgement happens in the context that holds the
        // record. Done and launch activation trigger the sync.
        let transport = WatchSessionTransport()
        // A live match the phone sent as an immediate message.
        transport.onLiveMatch { session.receiveLive($0) }
        let coordinator = WatchSyncCoordinator(
            repository: syncRepository, pendingSync: pendingSync, transport: transport, session: session
        )
        // The free-demo gate: StoreKit Pro here, or Pro and the shared match
        // count pushed by the iPhone (cached, so it works offline from Apple).
        let access: WatchAccess
        #if DEBUG
        if let demo {
            access = demo.makeAccess(suiteName: "WatchDemo")
        } else {
            access = WatchAccess(
                counter: WatchLifetimeCounter(), cache: WatchEntitlementCache(), entitlements: WatchStoreKitEntitlements()
            )
        }
        #else
        access = WatchAccess(
            counter: WatchLifetimeCounter(), cache: WatchEntitlementCache(), entitlements: WatchStoreKitEntitlements()
        )
        #endif
        // The player picker's list: the phone's, cached so it works offline.
        let directory: WatchPlayerDirectory
        var lastPlayers = LastUsedPlayers()
        #if DEBUG
        if let demo {
            directory = WatchPlayerDirectory(suiteName: "WatchDemo")
            lastPlayers = demo.seedPlayers(directory: directory, suiteName: "WatchDemo")
        } else {
            directory = WatchPlayerDirectory()
        }
        #else
        directory = WatchPlayerDirectory()
        #endif
        coordinator.onPhoneState = {
            access.apply($0)
            directory.apply($0)
            // A layout chosen in the iPhone's Settings, if newer than ours; the
            // real defaults, not the demo suite (the demo never gets phone state).
            ScoringLayoutPreference.applyIncoming($0.scoringLayout)
            // The match the phone is scoring, from its latest context.
            if let live = $0.liveMatch { session.receiveLive(live) }
        }
        coordinator.start()
        #if DEBUG
        WatchAutoSync.playAndFinishIfRequested(on: session, arguments: ProcessInfo.processInfo.arguments)
        #endif

        self.modelContainer = container
        self.initialFlow = flow
        self.syncCoordinator = coordinator
        self.access = access
        self.directory = directory
        self.initialPlayers = lastPlayers
        self.workout = workout
        _session = State(initialValue: session)
    }

    var body: some Scene {
        WindowGroup {
            WatchRootView(
                session: session, access: access, workout: workout,
                directory: directory, initialPlayers: initialPlayers, initialFlow: initialFlow
            )
        }
    }

    /// The Watch store is local-only (no iCloud entitlement). If the on-disk
    /// store cannot be opened, scoring still has to work, so fall back to an
    /// in-memory store rather than failing at launch; the match in progress
    /// then simply isn't recoverable after a relaunch.
    private static func makeContainer() -> ModelContainer {
        if let container = try? PersistenceContainer.makeLocalOnlyContainer() { return container }
        do {
            return try PersistenceContainer.makeLocalOnlyContainer(isStoredInMemoryOnly: true)
        } catch {
            fatalError("Failed to create any model container: \(error)")
        }
    }
}
