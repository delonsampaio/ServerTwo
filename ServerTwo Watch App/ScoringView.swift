import SwiftUI
import PickleballKit

/// Two big tap zones and a dedicated Undo button. Side by side (the default:
/// thicker targets, easier to hit) puts Team A on the left and Team B on the
/// right; stacked puts them one above the other, each as wide as the screen,
/// which suits long names and the largest text sizes (Rules > Layout).
struct ScoringView: View {
    let session: StandaloneMatchSession
    let workout: WorkoutController

    @State private var confirmingEnd = false
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @AppStorage(ScoringLayoutPreference.key) private var layout = ScoringLayoutPreference.defaultLayout

    var body: some View {
        Group {
            if let direction = session.sideSwitchNotice {
                SideSwitchNoticeView(
                    direction: direction,
                    threshold: session.configuration?.winningScore.sideSwitchThreshold ?? 0,
                    onAcknowledge: { session.acknowledgeSideSwitchNotice() }
                )
            } else {
                zones
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .centredTitleBar(session.matchFormat == .bestOfOne ? "Match" : "Game \(session.currentGameIndex + 1)")
        .overlay(alignment: .top) { remoteChangeBanner }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("End Match", systemImage: "xmark") { confirmingEnd = true }
                    .accessibilityIdentifier("End Match")
            }
        }
        .alert("End match?", isPresented: $confirmingEnd) {
            Button("End Match", role: .destructive) {
                // The flow shows Home by itself once the session is idle.
                session.abandon()
            }
            Button("Keep Playing", role: .cancel) {}
        } message: {
            Text("The score will not be saved.")
        }
    }

    /// "Updated from the iPhone": both devices changed the match at once and
    /// the other one's change was kept. Shown for a few seconds.
    @ViewBuilder
    private var remoteChangeBanner: some View {
        if let note = session.remoteChangeNote {
            Text(note)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.thinMaterial, in: Capsule())
                .padding(.top, 2)
                .allowsHitTesting(false)
                .accessibilityAddTraits(.isStaticText)
                .task(id: note) {
                    try? await Task.sleep(for: .seconds(3))
                    session.clearRemoteChangeNote()
                }
        }
    }

    private var zones: some View {
        VStack(spacing: 4) {
            scoreZones
            // Undo keeps the room it needs; the call and then the heart rate
            // take what is left. In doubles side-out on a small watch the word
            // "Undo" does not leave room for the heart rate, so Undo first
            // shrinks to its icon; only then does the heart rate go, never the
            // call or Undo.
            ViewThatFits(in: .horizontal) {
                bottomRow(showingHeartRate: true, compactUndo: false)
                bottomRow(showingHeartRate: true, compactUndo: true)
                bottomRow(showingHeartRate: false, compactUndo: false)
            }
        }
        .scenePadding(.horizontal)
        // Every point of height goes to the tap zones: the Undo button's bottom
        // edge may run into the display's bottom margin (its corners follow the
        // screen's), which gives each zone more than the 44 pt minimum height
        // on the smaller watches.
        .ignoresSafeArea(.container, edges: .bottom)
    }

    /// Team A on top or on the left, Team B below or on the right. Stacked
    /// zones are wide and thin; side-by-side zones are narrower but much
    /// taller, a thicker target for a quick tap (Rules > Layout).
    ///
    /// Both zones show the same form of the name: the longest level (full
    /// names, first name and last initial, first names) at which both fit, so
    /// the pair never reads "Delon Sampaio" beside "Priya R.". Only the last
    /// level may wrap or be cut off.
    ///
    /// In side by side the captions under the score also have to fit the
    /// narrow zone, and must be the same size in both: the largest size at
    /// which both fit is chosen, trying every name level at a size before
    /// moving to a smaller one (the name gives way first).
    private var scoreZones: some View {
        let nameLevels = max(session.teamNameVariants(for: .teamA).count, session.teamNameVariants(for: .teamB).count)
        let sizes = layout == .sideBySide ? ScoreZone.captionSizes.count : 1
        let combos = (0..<sizes).flatMap { size in (0..<nameLevels).map { (size: size, name: $0) } }
        return ViewThatFits(in: .horizontal) {
            ForEach(combos.indices, id: \.self) { index in
                zonePair(
                    nameLevel: combos[index].name,
                    wrapsName: combos[index].name == nameLevels - 1,
                    captionLevel: combos[index].size,
                    isLastResort: index == combos.count - 1
                )
            }
        }
    }

    @ViewBuilder
    private func zonePair(nameLevel: Int, wrapsName: Bool, captionLevel: Int, isLastResort: Bool) -> some View {
        if layout == .sideBySide {
            EqualWidthHStack(spacing: 4) {
                ScoreZone(session: session, team: .teamA, layout: layout, nameLevel: nameLevel, wrapsName: wrapsName, captionLevel: captionLevel, isLastResort: isLastResort)
                ScoreZone(session: session, team: .teamB, layout: layout, nameLevel: nameLevel, wrapsName: wrapsName, captionLevel: captionLevel, isLastResort: isLastResort)
            }
            // Half-width zones are the narrow ones: let them run a little past
            // the scene padding (the zones sit in the middle of the screen,
            // clear of the rounded corners).
            .padding(.horizontal, -6)
        } else {
            VStack(spacing: 4) {
                ScoreZone(session: session, team: .teamA, layout: layout, nameLevel: nameLevel, wrapsName: wrapsName, captionLevel: captionLevel, isLastResort: isLastResort)
                ScoreZone(session: session, team: .teamB, layout: layout, nameLevel: nameLevel, wrapsName: wrapsName, captionLevel: captionLevel, isLastResort: isLastResort)
            }
        }
    }

    private func bottomRow(showingHeartRate: Bool, compactUndo: Bool) -> some View {
        HStack(spacing: 6) {
            undoButton(compact: compactUndo)
            if let call = session.scoreCall {
                scoreCallPill(call)
            }
            if showingHeartRate, let bpm = workout.heartRate, !isLuminanceReduced {
                heartRateReadout(bpm)
            }
        }
    }

    /// What the server says before serving ("7–5–2"): serving score, receiving
    /// score, server number. The zones are in fixed top and bottom order, so
    /// the serving score is not always the one on top. Doubles side-out only.
    /// Capped at `.large` like the heart rate, so it stays small beside Undo.
    private func scoreCallPill(_ call: String) -> some View {
        Text(call)
            .font(.footnote.weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .frame(minHeight: 36, maxHeight: 36)
            .overlay(Capsule().stroke(Color.secondary, lineWidth: 1))
            .dynamicTypeSize(...DynamicTypeSize.large)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(session.spokenScoreCall ?? call)
            .accessibilityIdentifier("ScoreCall")
    }

    /// Keeps the flexible width at 36 pt tall, not 44: it is the least-used
    /// button, and the points go to the tap zones. The readouts beside it are
    /// small and only take what they need.
    private func undoButton(compact: Bool) -> some View {
        Button {
            session.undo()
            // An undo can bring the "Switch back" notice up; one haptic,
            // the stronger one, not a click and then a notification.
            if session.sideSwitchNotice != nil {
                WatchHaptics.playNotice()
            } else {
                WatchHaptics.playUndo()
            }
        } label: {
            Group {
                if compact {
                    Image(systemName: "arrow.uturn.backward")
                } else {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
            }
            .font(.footnote.weight(.semibold))
            // Drawn here rather than by `.bordered`, which adds its own
            // padding outside the frame (a "36 pt" Undo was 40 pt tall, taller
            // than the call beside it and 4 pt out of the zones' height).
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            .background(Color.white.opacity(0.2), in: Capsule())
            .opacity(session.canUndo ? 1 : 0.4)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!session.canUndo)
        .accessibilityLabel("Undo last point")
        .accessibilityIdentifier("Undo")
    }

    /// Hidden in Always-On and while no rate exists; the zones above keep their
    /// height because it shares the Undo row. Capped at `.large` so it
    /// stays small beside Undo.
    private func heartRateReadout(_ bpm: Int) -> some View {
        HStack(spacing: 2) {
            Image(systemName: "heart.fill")
            Text("\(bpm)").monospacedDigit()
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.red)
        .lineLimit(1)
        .fixedSize()
        .dynamicTypeSize(...DynamicTypeSize.large)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Heart rate, \(bpm) beats per minute")
        .accessibilityIdentifier("HeartRate")
    }
}

private struct ScoreZone: View {
    let session: StandaloneMatchSession
    let team: Team
    let layout: ScoringLayout
    /// Which form of the team name to show (see `ScoringView.scoreZones`), and
    /// whether this is the last, shortest one, which may wrap or be cut off.
    let nameLevel: Int
    let wrapsName: Bool
    /// Which size of caption and "Games" line to use in side by side (an index
    /// into `captionSizes`); the same for both zones.
    var captionLevel = 0
    /// The last candidate `scoreZones` tries: only then may a caption scale
    /// down to fit. Before that it must keep its natural width, so the test
    /// "does this size fit" sees how wide it really is.
    var isLastResort = true

    /// Largest first: (caption under the score, "Games N" line).
    static let captionSizes: [(caption: Font, games: Font)] = [
        (.footnote, .caption), (.caption, .caption2), (.caption2, .caption2),
    ]

    private var isServing: Bool { session.servingCaption(for: team) != nil }
    private var showsGames: Bool { session.matchFormat != .bestOfOne }

    var body: some View {
        Button {
            // The haptic goes in the callback, which runs before the snapshot
            // write, so it is not delayed by the disk. When the point raises
            // the side-switch notice only the stronger haptic plays.
            session.recordPoint(for: team) { outcome in
                if session.sideSwitchNotice != nil {
                    WatchHaptics.playNotice()
                } else {
                    WatchHaptics.play(for: outcome)
                }
            }
        } label: {
            Group {
                if layout == .sideBySide { sideBySideLabel } else { stackedLabel }
            }
            .foregroundStyle(.white)
            // A zone is a fixed-height surface (two share the screen with
            // Undo), so its text stops growing at xLarge instead of clipping;
            // VoiceOver reads the full label whatever the size.
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            // Half-width zones give up some side padding to the name and caption
            // (a 40 mm watch leaves each only about 60 pt).
            .padding(.horizontal, layout == .sideBySide ? 4 : 10)
            .padding(.vertical, layout == .sideBySide ? 3 : 0)
            // 44 pt floor: with large system text the title and Undo grow and
            // squeeze the zones, which must never get shorter than a tap target.
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
            // The serving team's zone is solid accent, the other a quiet
            // tint of it: a glanceable cue that backs up the text badge.
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.accentColor.opacity(isServing ? 1 : 0.28))
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(session.spokenSummary(for: team))
        .accessibilityHint(session.tapCaption(for: team))
        .accessibilityIdentifier(team == .teamA ? "Team A Zone" : "Team B Zone")
    }

    private var caption: String { session.servingCaption(for: team) ?? session.tapCaption(for: team) }

    /// The name at this zone's level. Every level but the last stays on one
    /// line at its full width, so the parent can tell when it does not fit.
    /// VoiceOver reads the full name from the zone's label.
    private func teamNameText(lines: Int, minimumScale: CGFloat) -> some View {
        let variants = session.teamNameVariants(for: team)
        let name = variants[min(nameLevel, variants.count - 1)]
        // Half-width zones break a pair at the "&" at every level ("Delon S." /
        // "& Sarah J."), so a longer form is judged by its longer half and can
        // fit in two lines instead of being skipped for needing one.
        let shown = layout == .sideBySide ? name.replacingOccurrences(of: " & ", with: "\n& ") : name
        // The name is the part that gives way: it is never taller than the
        // room left after the score and captions, which keep their size
        // (`layoutPriority(-1)`, and they are not allowed to shrink).
        // A single word ("Masterson") is scaled down to fit, never split in
        // the middle ("Master-" / "son").
        let allowedLines = shown.contains(where: \.isWhitespace) ? lines : 1
        return Group {
            if wrapsName {
                Text(shown).lineLimit(allowedLines).minimumScaleFactor(minimumScale)
                    // In side by side the captions decide whether a size fits:
                    // the last level of the name can always shrink and wrap.
                    .frame(minWidth: 0, idealWidth: layout == .sideBySide ? 0 : nil, maxWidth: .infinity)
            } else {
                Text(shown)
                    .lineLimit(allowedLines)
                    .minimumScaleFactor(minimumScale)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .layoutPriority(-1)
        .font(.footnote.weight(.semibold))
    }

    /// "Tap for 2nd Server" is too long for a zone at full size: it shrank
    /// while "SERVER 1" on the other zone did not, so the two lines looked
    /// like different sizes. The shorter forms are the same length as
    /// "SERVER 1"; VoiceOver keeps the full hint.
    private var shortCaption: String {
        // Half-width zones (about 60 pt on a 40 mm watch) have no room for the
        // arrow: the same size in both zones matters more than the arrow.
        let narrow = layout == .sideBySide
        switch caption {
        // "2nd Server" under the receiving team read as that team being the
        // second server; the arrow says what a tap leads to.
        case "Tap for 2nd Server": return narrow ? "Server 2" : "→ Server 2"
        case "Tap for Side Out": return narrow ? "Side Out" : "→ Side Out"
        case "Tap to Score": return narrow ? "+1 Point" : caption
        default: return caption
        }
    }

    /// Full-width zone: names and caption on the left, the score on the right.
    private var stackedLabel: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                // Players' names can be long ("Mike & Sarah"): the longest
                // form that fits on one line, shrunk a little at the last
                // step, then cut off at the end.
                teamNameText(lines: 1, minimumScale: 0.5)
                // The serving badge says who is up, in words, so the cue is
                // never colour alone; the receiving zone says what a tap
                // does, because it is not a point.
                Text(shortCaption)
                    .font(.caption2.weight(isServing ? .bold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
                if showsGames {
                    Text("Games \(session.gamesWon(for: team))")
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            // The score is always the same size: a long name gives way to
            // it (a shorter form, then smaller text), never the other way round.
            Text("\(session.score(for: team))")
                .font(.system(size: 52, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .layoutPriority(1)
        }
    }

    /// Half-width zone, name on top, the score in the middle, then the caption:
    /// the text wraps to two lines because each zone is only about half as wide.
    private var sideBySideLabel: some View {
        VStack(spacing: 2) {
            teamNameText(lines: 2, minimumScale: 0.6)
                .multilineTextAlignment(.center)
            Spacer(minLength: 0)
            Text("\(session.score(for: team))")
                .font(.system(size: 52, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                // A 52 pt line is about 62 pt tall, most of it empty space
                // above and below the digits. Reserving 46 pt gives that room
                // to the name, so the score and the captions keep their size
                // and a two-line name only has to shrink a little.
                .frame(height: 46)
                .layoutPriority(1)
            Spacer(minLength: 0)
            // The line that says who serves: footnote size when it fits, a
            // step or two smaller on a narrow watch (the same in both zones).
            Text(shortCaption)
                .font(Self.captionSizes[captionLevel].caption.weight(isServing ? .bold : .regular))
                .lineLimit(1)
                .minimumScaleFactor(isLastResort ? 0.6 : 1)
                .fixedSize(horizontal: !isLastResort, vertical: true)
            if showsGames {
                Text("Games \(session.gamesWon(for: team))")
                    .font(Self.captionSizes[captionLevel].games)
                    .lineLimit(1)
                    .minimumScaleFactor(isLastResort ? 0.5 : 1)
                    .fixedSize(horizontal: !isLastResort, vertical: true)
            }
        }
    }
}

/// The mid-game change of ends, in the deciding game only. Replaces the zones
/// (instead of overlaying them) so a tap meant to dismiss it cannot score.
private struct SideSwitchNoticeView: View {
    let direction: SideSwitchDirection
    let threshold: Int
    let onAcknowledge: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.title3)
                    .accessibilityHidden(true)
                Text(direction == .switchSides ? "Switch sides" : "Switch back")
                    .font(.headline)
                Text(direction == .switchSides
                     ? "A team reached \(threshold). Change ends."
                     : "The score went back under \(threshold). Return to your starting ends.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                Button(action: onAcknowledge) {
                    Text("OK").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("Dismiss Side Switch")
            }
        }
    }
}

/// Two zones of the same width, each half of what is offered. Its ideal width
/// is twice the wider zone's, so a `ViewThatFits` asks "does the wider of the
/// two fit its half?" and not "do the two fit side by side?".
private struct EqualWidthHStack: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideals = subviews.map { $0.sizeThatFits(.unspecified) }
        let count = CGFloat(subviews.count)
        let idealWidth = (ideals.map(\.width).max() ?? 0) * count + spacing * max(count - 1, 0)
        return CGSize(
            width: proposal.width ?? idealWidth,
            height: proposal.height ?? ideals.map(\.height).max() ?? 0
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let count = CGFloat(subviews.count)
        let width = (bounds.width - spacing * (count - 1)) / count
        for (index, subview) in subviews.enumerated() {
            subview.place(
                at: CGPoint(x: bounds.minX + CGFloat(index) * (width + spacing), y: bounds.minY),
                proposal: ProposedViewSize(width: width, height: bounds.height)
            )
        }
    }
}
