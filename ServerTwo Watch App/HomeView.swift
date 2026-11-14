import SwiftUI
import PickleballKit

struct HomeView: View {
    @Binding var rules: LastUsedRules
    @Binding var players: LastUsedPlayers
    let directory: WatchPlayerDirectory
    let access: WatchAccess
    /// A match being scored on the iPhone, if any; Follow joins it.
    var followOffer: LiveMatchState?
    var onFollow: () -> Void = {}
    var onNotNow: () -> Void = {}
    let onStart: () -> Void
    @State private var showingRules = false
    @State private var showingPlayers = false

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                // The system navigation title sits at the leading edge beside
                // the clock; the app name reads better centred on Home.
                Text("Server Two")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)

                if let offer = followOffer {
                    followCard(offer)
                }

                // The rules Start Match will use, so the player sees them
                // without opening the sheet.
                Text(rules.configuration.summaryText(matchFormat: rules.matchFormat))
                    .font(.footnote)
                    .foregroundStyle(Color.secondaryText)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .accessibilityIdentifier("RulesSummary")

                Button(action: onStart) {
                    Text("Start Match")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!access.canStartMatch)
                .accessibilityIdentifier("Start Match")

                // No purchase UI on the watch in v1: the unlock happens on the
                // iPhone and reaches here over WatchConnectivity.
                if !access.canStartMatch {
                    Text("Free demo used. Unlock Server Two Pro on your iPhone.")
                        .font(.footnote)
                        .foregroundStyle(Color.secondaryText)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("DemoUsed")
                }

                playersRow

                Button("Rules") { showingRules = true }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("Rules")
            }
        }
        .sheet(isPresented: $showingRules) {
            RulesSheet(rules: $rules)
        }
        .sheet(isPresented: $showingPlayers) {
            PlayersSheet(lastPlayers: $players, playMode: rules.configuration.playMode, directory: directory)
        }
    }

    /// "Delon S. & Sarah J." over "vs Priya R. & Tom A.", at the same level of
    /// shortening on both lines (full names, first name and last initial, first
    /// names); only the last level may wrap or be cut off.
    private func teamLines(_ chosen: WatchMatchPlayers) -> some View {
        let a = chosen.teamNameVariants(for: .teamA)
        let b = chosen.teamNameVariants(for: .teamB)
        let levels = max(a.count, b.count)
        func line(_ variants: [String], _ level: Int, prefix: String, wraps: Bool) -> some View {
            let text = prefix + variants[min(level, variants.count - 1)]
            return Group {
                if wraps {
                    Text(text).lineLimit(2).minimumScaleFactor(0.6).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(text).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        return ViewThatFits(in: .horizontal) {
            ForEach(0..<levels, id: \.self) { level in
                VStack(spacing: 1) {
                    line(a, level, prefix: "", wraps: level == levels - 1)
                    line(b, level, prefix: "vs ", wraps: level == levels - 1)
                }
            }
        }
    }

    /// "Match on your iPhone", its score so far and the choice to join it. The
    /// match is only joined when Follow is tapped.
    private func followCard(_ offer: LiveMatchState) -> some View {
        let match = PickleballMatch(resuming: offer.snapshot, proUnlocked: true, demoPointCap: nil)
        let score = "\(match.currentGame.state.teamAScore)–\(match.currentGame.state.teamBScore)"
        return VStack(spacing: 4) {
            Text("Match on your iPhone")
                .font(.footnote.weight(.semibold))
            Text("\(offer.teamAName) vs \(offer.teamBName)")
                .font(.caption2)
                .foregroundStyle(Color.secondaryText)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Text(score)
                .font(.title3.weight(.bold))
                .monospacedDigit()
            Button(action: onFollow) {
                Text("Follow").frame(maxWidth: .infinity, minHeight: 40)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("Follow Match")
            Button("Not now", action: onNotNow)
                .font(.footnote)
                .accessibilityIdentifier("Not Now")
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    /// "Players" and, under it, who is chosen for the next match (nothing when
    /// nobody is). Optional: Start Match works without it.
    private var playersRow: some View {
        let mode = rules.configuration.playMode
        let summary = players.selection.summary(for: mode)
        let chosen = players.selection.matchPlayers(for: mode)
        return Button { showingPlayers = true } label: {
            VStack(spacing: 2) {
                Text("Players")
                // One team a line, both in the same form (the longest where
                // both fit), so a long name never spills out of the button.
                if summary != nil {
                    teamLines(chosen)
                        .font(.caption2)
                        .foregroundStyle(Color.secondaryText)
                        .multilineTextAlignment(.center)
                }
            }
            // A little clear of the button's rounded ends.
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.map { "Players, \($0)" } ?? "Players")
        .accessibilityHint("Choose who plays the next match")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("Players")
    }
}

/// Doubles/singles, scoring format and match length: the three choices a
/// courtside player actually changes. Everything else (target score, win by
/// two, timeouts) keeps the last-used configuration's values, since rich setup
/// lives on the phone. Changes save immediately: there is no Cancel to forget.
struct RulesSheet: View {
    @Binding var rules: LastUsedRules
    @Environment(\.dismiss) private var dismiss
    @AppStorage(WorkoutPreference.key) private var recordsWorkout = true
    @AppStorage(ScoringLayoutPreference.key) private var scoringLayout = ScoringLayoutPreference.defaultLayout

    var body: some View {
        NavigationStack {
            Form {
                Picker("Play", selection: $rules.configuration.playMode) {
                    Text("Doubles").tag(PlayMode.doubles)
                    Text("Singles").tag(PlayMode.singles)
                }
                Picker("Scoring", selection: scoringBinding) {
                    Text("Side-out").tag(false)
                    Text("Rally").tag(true)
                }
                Picker("Games", selection: $rules.matchFormat) {
                    Text("Single game").tag(MatchFormat.bestOfOne)
                    Text("Best of 3").tag(MatchFormat.bestOfThree)
                    Text("Best of 5").tag(MatchFormat.bestOfFive)
                }
                // Read when a match starts; a match already under way keeps
                // the workout it began with.
                // Side by side zones are narrower and taller, a thicker target;
                // stacked are wide and thin, better for long names. Read live
                // by the scoring screen.
                Picker("Layout", selection: layoutBinding) {
                    Text("Side by side").tag(ScoringLayout.sideBySide)
                    Text("Stacked").tag(ScoringLayout.stacked)
                }
                .accessibilityIdentifier("Scoring Layout")
                Toggle("Record workout", isOn: $recordsWorkout)
                    .accessibilityIdentifier("Record workout")
            }
            .navigationTitle("Rules")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onChange(of: rules.configuration) { rules.save() }
        .onChange(of: rules.matchFormat) { rules.save() }
    }

    /// Choosing stamps the time and tells the iPhone, so its Settings shows
    /// the same layout (the later choice, here or there, wins).
    private var layoutBinding: Binding<ScoringLayout> {
        Binding(
            get: { scoringLayout },
            set: {
                ScoringLayoutPreference.record($0)
                WatchSessionTransport.reportState()
            }
        )
    }

    /// Rally with the freeze rule off is the only variant offered here; a
    /// phone-configured freeze setting is replaced when the player picks a
    /// scoring format on the watch.
    private var scoringBinding: Binding<Bool> {
        Binding(
            get: { rules.configuration.scoringFormat != .sideOut },
            set: { rules.configuration.scoringFormat = $0 ? .rally(freeze: false) : .sideOut }
        )
    }
}
