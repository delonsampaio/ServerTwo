# Live match: mirroring phone and Watch, then sharing with other people

Status: phase 1 (mirroring) built 2026-11-14, awaiting device checks (see the device checklist next to the plan). Phase 2 (sharing) not started.

## Intent

Today a match lives on one device. The Watch scores standalone and sends the finished match to the phone; the phone scores its own matches; the Live Activity shows the phone's match on the Lock Screen. You want to **follow a live match on the other device** (and score from either), and later **let other people follow it**.

Two phases, in this order:

1. **Mirroring (your own phone and Watch).** One match, visible live on both, scorable from either.
2. **Sharing (other people).** Friends and family follow the live score on their phone or Watch. Read-only.

Phase 2 reuses phase 1's payload, so phase 1 is built to carry it.

## Goals

- A point scored on the Watch shows on the phone within about a second while the two are in range. A point scored on the phone shows on the Watch within about a second of the Watch screen being awake (see Transport).
- Either device can keep scoring alone when the other is away, and they reconcile when reconnected.
- A match is saved to History exactly once, however many devices touched it, and counts once toward the free demo.
- The phone's Live Activity keeps showing a match that is being scored on the Watch.
- No new scoring rules: the engine in PickleballKit stays the only source of rules.

## Non-goals (phase 1)

- Other people following the match (phase 2).
- Two people scoring the same match from two phones.
- Mirroring a match that was started before this feature existed.
- Android, web, or a custom server.

## What exists (checked in the code)

- `PickleballMatch` is a `final class` and the scoring engine on both devices (phone: `ActiveMatchController`; Watch: `StandaloneMatchSession`).
- `MatchSnapshot` (Codable) holds the engine state: configuration, format, every completed game with its history, the current game's state and history, games won, `startedAt`. That includes the first server, serving team, server number, timeouts and `hasSideSwitched`. Both devices already resume from it after a crash.
- **What the snapshot does not hold**, and each device keeps elsewhere: a match id (neither controller creates one at the start: the phone's `saveCompletedMatch` makes one at save time, the Watch's `saveIfNeeded` at the deciding point); team names and players (phone: `ActiveMatchInfo` keeps player ids only; Watch: `WatchPlayersStore`); `gameCompletionDates` (in memory, reset to nil by `resumeIfNeeded()` on both); the "Game Over" hold and side-switch prompt state (Watch: `isGameOver` and `sideSwitchTracker` in the session, `isGameOver` re-derived on resume from the snapshot; phone: view `@State` in `ScoringView`).
- The Watch saves the match **at the deciding point** (counting it toward the demo and queuing it for the phone), and `undo()` of that point removes the record, the pending entry and the count. It also drives the workout through `onLifecycleEvent` (`started`, `decided`, `reopened`, `finished`, `abandoned`). The phone saves only at "Finish Match", and `saveCompletedMatch` does not check for an existing record with the same id.
- The phone's `ScoringView` resets its prompts and side-switch tracker whenever the match object changes (`onChange` of `ObjectIdentifier(match)`). The phone's Voice Announcer and haptics follow the match state, not the tap. The Watch has no announcer.
- WatchConnectivity today: the phone pushes one application context (`PhoneStateContext`: Pro, count, players, layout); the Watch pushes one application context of its own (the layout choice); finished matches go by `transferUserInfo` with an acknowledgement and are de-duplicated by id on the phone.

## Design: phase 1, mirroring

### The state that is replicated: `LiveMatchState`

A Codable value, versioned (`schemaVersion`; a device ignores a newer version than it understands, so an app updated on one device only never breaks the other):

- `matchID` (created at match start on whichever device starts it, used by every save path),
- `phase`: live, ended or cancelled,
- the engine `MatchSnapshot`,
- team names and the players on each side as `SyncedPlayerRef` (the neutral type the Watch sync already uses: saved-player id if known, name),
- `gameCompletionDates`,
- `version`: a revision number plus the author's device id, and `baseRevision`, the revision the author's change was made on top of.

### Which changes bump the revision

Only **engine changes**: a point, undo, score correction, timeout, and the match start, finish and cancel. Acknowledgements on one device (dismissing Game Over, "Switch sides") are **not** replicated: the engine already created the next game, and each device derives its own Game Over and side-switch prompts from the state it holds, as the Watch already does when it resumes. A remote update that changes the number of completed games resets the local acknowledgement, so the prompt appears on both devices. This avoids a prompt dismissal overwriting a real point.

**Dismissing a prompt is shared, but not as a change** (added 2026-11-28 after trying it on devices: OK on one device left "Switch sides" open on the other). A dismissal adds a key (`LiveAcknowledgement`: which game, switch or switch back, or which Game Over) to a set carried with the state. The set only grows, both devices keep every key they hear of whatever the revision, and the version does not change, so it can never overwrite a point. A device closes a prompt whose key it has, and does not show one that was already dismissed elsewhere. Each key also records the revision it was made at, and the state records when the game count and the side-switch flag last changed, so a dismissal only covers a prompt raised at or before it: crossing 6 again after an undo, or replaying a game-ending point, needs a new dismissal (fixed the same day: the first version reused the old key and the repeat was skipped or closed at once). Dismissals sent and received are logged under the Console category `LiveMirror`.

Applying a received state, or following a match, **never bumps the revision and never sends anything back**. Only a local engine change does. That prevents echo loops.

### Conflicts

Each device remembers the last revision it saw from the other.

- Incoming `baseRevision` equals my current revision: a normal next step. Apply it silently.
- Otherwise both sides changed the match from the same base. The higher revision wins (ties: the higher device id). If mine loses, apply theirs and show "Updated from the Watch" (or "from the iPhone"); VoiceOver announces it. If mine wins, send my state again so the other device converges.
- A score correction open on one device while the other scores: the correction sheet closes with the same note if its base changed.

Offline scoring on both devices at once is the same case on a larger scale: when they reconnect, one history wins. That is stated in the Settings text.

### Applying a state

On the phone, the received snapshot is applied **in place** on the existing `PickleballMatch` (a new `apply(snapshot:)` in the kit), not by swapping in a new object. Swapping would change the object identity on every point and `ScoringView` would dismiss any open sheet and re-seed its side-switch tracker (so "Switch sides" would never show). The Watch does the same.

After applying, each device does its own follow-ups: derive the prompts, set `gameCompletionDates`, update the Live Activity (phone), persist its snapshot, and on the Watch emit the matching lifecycle events (`started` when following, `decided` / `reopened` when the deciding point appears or is undone remotely, `finished` or `abandoned` when the match ends) so the workout starts, pauses, saves or is discarded correctly. The phone does not buzz for a remote point; its Voice Announcer, which already follows the state, speaks it while the scoring screen is showing.

### Transport

WatchConnectivity keeps **one application-context dictionary per direction**, and `updateApplicationContext` replaces it. So the live state cannot be sent as a context of its own: it would erase the Pro flag, the player list and the layout. `PhoneStateContext` (phone to Watch) gains an optional `liveMatch`, and the Watch gets a matching `WatchStateContext` (layout choice plus `liveMatch`). Every send writes the whole merged dictionary.

- Other device **reachable**: `sendMessage`, so it arrives at once. A phone to Watch message only gets through while the Watch app is in the foreground; with the wrist down it is not reachable (even in a workout, this is unverified and must be measured).
- Always also the application context, so a device that was away or asleep gets the latest state when it next connects (the Watch gets it when the wrist is raised). Latest value only is what is wanted.
- Never `transferUserInfo` for live state (it queues every message). Finished matches keep using it.
- The state must stay under the size limit (not documented; to be measured with a five-game match, and trimmed if needed). A transport protocol with a fake sits behind all of this so the logic is tested without a device.

### Starting, adopting and ending

- **Start.** A match started on one device announces itself. The other shows "Match in progress on your Watch/iPhone" with **Follow**; it never joins silently. Both devices already in different matches: the newer one asks which to keep.
- **Adopt.** Following turns the received state into that device's own in-progress match. On the phone this means `ActiveMatchInfo` keeps the players as `SyncedPlayerRef`, not only ids, and resolves or creates saved players when the match is saved (so a name typed on the Watch is not lost, and no player is created for a match that is cancelled).
- **Ended matches stay ended.** The cached application context survives on the device, so a finished or cancelled match is sent as a state with `phase` ended or cancelled and a higher revision, and each device keeps a short list (last 20) of ended match ids so an old cached context never offers to follow a match that is over.
- **Cancel** on either device ends it on both, after the usual confirmation.

### Saving once

- The match id is created at the start and every save uses it. `saveCompletedMatch` becomes idempotent by id: if a record with that id already exists (or the id is in the seen set), it returns it and does not insert again or count again. The existing import path already works this way.
- Watch scored the deciding point: it saves as today and the phone drops its copy of the match when the import (or the ended state) arrives. Phone scored it: the phone saves at Finish Match with the shared id; the Watch's own pre-save (if it has one) arrives by `transferUserInfo` and is recognised as a duplicate.
- Undoing the deciding point on the other device runs the Watch's existing `unsaveFinishedMatch()` path (record, pending entry, demo count) and emits `reopened`. A match that ends remotely is saved or marked finished on the Watch by the same code, so the workout is finished with the match id and not left running or discarded.
- The free demo counts the match once, by id (the shared count is already a max, not a sum).

### Live Activity

Once started, a Live Activity can be updated and ended from the short background wakes WatchConnectivity gives the phone app; the update must finish before the wake ends (the handler waits for the Live Activity queue, with a background task). **Starting** one needs the app in the foreground. Today `LiveActivityController` has one retry and spends it on a start attempt that fails in the background, so it would never start once the phone is unlocked. Fix: attempts made while the app is not active do not use the retry, and the start is attempted when the app becomes active or you Follow. A Watch-started match therefore shows on the Lock Screen once you have opened the phone app (or followed it) once; after that it updates by itself. This is stated in the settings text.

### What does not replicate

- Phone-only display state: R/L partner swaps stay per device.
- Acknowledgements (Game Over, Switch sides) as above.

### Rules and money

- Following a match is not starting one, so a free user can follow. A match started on either device follows the existing one-free-match limit.
- Mirroring is free (your own devices, no server cost).

## Testing

- Kit tests, tests first: revision and base rules, conflict outcomes (fast-forward, concurrent edit, older state), no echo on apply, ended-match tombstones, schema version ignore, in-place apply keeps object identity, idempotent save by id, remote undo of the deciding point, remote finish and cancel lifecycle events. All with a fake transport.
- App tests: phone applying a state without resetting prompts, players resolved at save, Home card, Live Activity retry rule.
- A DEBUG-only simulator transport (a shared file plus a Darwin notification between the two simulators) is a possible way to see mirroring on screen without devices. Not verified to work; only worth it if it is cheap.
- Real devices only: delivery latency, reachability with the wrist down and in Always-On, background delivery, two devices scoring at once, Live Activity start. Checklist for you, like the Watch sync one.

## Design: phase 2, sharing (outline only, own spec later)

- The same state, reduced to display fields (display names only, score, serving, expiry), published for followers to read.
- Gemini advised against CloudKit `CKShare` for this: viewers need an Apple ID and the app, shares expose participants, and push for shared zones is slow. Its alternative is a CloudKit **public database** record keyed by a random unguessable id, written only by the scorer, read by anyone with the link, with a small web viewer on the GitHub Pages site (CloudKit JS). Unverified here; the next spec decides, including privacy text and expiry.
- Likely behind Pro for the person sharing.

## Review log (Gemini, checked against the code)

Adopted, all confirmed in the code: one application context per direction would be overwritten (merge into the existing contexts); replacing the match object resets `ScoringView`; no match id and no idempotent save; Watch-typed players lost on a phone finish; `gameCompletionDates` reset on resume; Watch deciding-point save, undo and workout events have to run on remote changes; acknowledgements must not bump the revision; `baseRevision` to tell a normal step from a conflict; ended-match tombstones; Live Activity start and retry; phone haptics and announcer follow the state (this corrects the first draft); schema version.

Adjusted: the Game Over hold is not entirely missing (the Watch re-derives it on resume); the neutral player type already exists (`SyncedPlayerRef`).

Not adopted or unverified: Gemini's exact latency and size figures (marked unverified, measure on devices); the Darwin-notification simulator transport (idea only); the Phase 2 mechanism (decided in its own spec).

## Decisions (made 2026-11-14, all as recommended)

1. Conflicts: newest wins, with a visible note on the device that lost.
2. The other device asks before following.
3. Mirroring your own devices is free; sharing with other people will be Pro.
4. The Watch starts a workout when it follows a phone match (the Record workout switch still applies).
5. The phone's announcer keeps speaking Watch-scored points while its scoring screen is open.
6. (2026-11-28) The phone follows a Watch match by itself by default (Settings switch to be asked instead), never while a match is under way or being set up on the phone, and with the app closed posts a local notification: "Following your Watch match", or "Match on your Watch" with Follow and Not Now. The Watch cannot be woken on demand, so it keeps the Follow card on Home.

## Size and cost

About eight tasks: (1) `LiveMatchState`, versions, conflict rules and in-place apply in the kit; (2) idempotent save by id, match id at start, `gameCompletionDates` and players carried; (3) replication coordinator, merged contexts and transports on both sides; (4) Watch: follow, adopt, lifecycle events, remote undo and finish; (5) phone: follow, adopt, players as refs, Home card, no reset, no remote haptics; (6) Live Activity retry fix and mirrored updates; (7) ended-match handling and cancel; (8) settings text, copy, roadmap, device checklist. Roughly 4 to 6 sessions like today's. Built by sonnet subagents with reviews: about 3 million tokens; inline with light review about 40 percent of that. Recommendation: inline for the pure logic (1, 2, 7), subagents for the screens (4, 5).
