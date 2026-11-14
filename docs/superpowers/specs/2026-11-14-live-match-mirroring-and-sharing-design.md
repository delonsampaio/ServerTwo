# Live match: mirroring phone and Watch, then sharing with other people

Status: draft for review. Nothing is built.

## Intent

Today a match lives on one device. The Watch scores standalone and sends the finished match to the phone; the phone scores its own matches; the Live Activity shows the phone's match on the Lock Screen. You want to **follow a live match on the other device** (and score from either), and later **let other people follow it**.

Two phases, in this order:

1. **Mirroring (your own phone and Watch).** One match, visible live on both, scorable from either.
2. **Sharing (other people).** Friends and family follow the live score on their phone or Watch. Read-only.

Phase 2 reuses phase 1's payload, so phase 1 is built to carry it.

## Goals

- A point scored on the Watch shows on the phone within about a second while the two are in range, and the other way round.
- Either device can keep scoring alone when the other is away, and they reconcile when reconnected.
- A match is saved to History exactly once, however many devices touched it.
- The phone's Live Activity can show a match that is being scored on the Watch.
- No new scoring rules: the engine in PickleballKit stays the only source of rules.

## Non-goals (phase 1)

- Other people following the match (phase 2).
- Two people scoring the same match from two phones.
- Mirroring a match that was started before this feature existed.
- Android, web, or a custom server.

## What already exists

- `PickleballMatch` is the scoring engine on both devices (the phone through `ActiveMatchController`, the Watch through `StandaloneMatchSession`).
- `MatchSnapshot` (Codable) is the engine's full state: configuration, match format, every completed game with its history, the current game's state and history, games won, `startedAt`. Both devices already resume a match from it after a crash.
- The phone and Watch already exchange state over WatchConnectivity: the phone pushes an application context (Pro, count, players, layout), the Watch sends finished matches by `transferUserInfo` with an acknowledgement, and the phone de-duplicates by match id.
- Each side keeps its own team names/players in its own model (phone: saved players; Watch: names only).

## Design: phase 1, mirroring

### Approach: replicate the whole match state, newest wins

After every change (point, undo, score correction, timeout, next game, side-switch acknowledgement), the device that made the change sends a **`LiveMatchState`**: the engine's `MatchSnapshot` plus what the snapshot lacks (match id, team names and the players on each side, the first server if the snapshot does not already hold it (to confirm in the code), whether a side-switch notice is showing, who scored last) and a **revision** (a counter that goes up with every change, with the device id as tie-break).

The receiving device replaces its engine with the received state (the same path as resuming after a crash) when the revision is newer than its own, and ignores it otherwise. Because both devices already run the same engine from the same snapshot, no UI has to be rebuilt: the phone's scoring screen and the Watch's scoring screen both keep working, and each simply receives updates from the other.

Why this and not the alternatives:

- **One device owns the match, the other only displays and sends requests.** Simplest to reason about, but the Watch can no longer score when the phone is out of range, which breaks the standalone Watch you already use at the court.
- **Replicate actions and replay them on both engines.** Smaller messages, but both devices must apply identical actions in identical order; two offline devices scoring differently would need real merge logic. The snapshot approach needs none, and a match snapshot is small (a few KB).

### Conflicts

If both devices change the match before either hears the other, the higher revision (then the higher device id) wins and the other device's change is replaced by the winner's state. This is rare (two taps within the delivery delay) and is visible, not silent: the losing device shows "Updated from the Watch" (or "from the iPhone") for a moment. Offline scoring on both sides at once is the same case on a larger scale: when they reconnect, one history wins. That is acceptable for a pickleball match and is stated in the settings text.

### Transport

- While the other device is **reachable**: `sendMessage` with the state, so it arrives at once.
- Always also: `updateApplicationContext` with the latest state, so a device that was away or not running gets the newest state when it next connects (latest value only, which is all that is needed).
- Never `transferUserInfo` for live state (it queues every message; stale ones are noise). Finished matches keep using it as today.

### Starting, adopting and ending

- **Start.** A match started on one device announces itself. The other device shows "Match in progress on your Watch/iPhone" with a **Follow** button, and the live view if you follow it. A device never joins silently (it might be mid-match itself).
- **Adopt.** Following turns the received state into that device's own in-progress match (like a resume). Scoring there then replicates back.
- **One match at a time.** If both devices already have a different match in progress, the newer one shows a choice (follow the other, or keep yours and stop mirroring).
- **Finish.** Whichever device finishes the match saves it to History and tells the other to drop its copy. A match is saved once: the Watch's existing id-based import (and "seen" set) already prevents a duplicate if the Watch also delivers it. The free-demo counter counts it once.
- **Cancel / End Match** on either device ends it on both, after the usual confirmation.

### What shows where

- **Phone, Watch match in progress:** a card on Home (and the Play tab) with the live score, who serves, games won; tapping Follow opens the normal scoring screen. The **Live Activity** is driven from the mirrored state, so the Lock Screen and Dynamic Island show a match scored on the Watch.
- **Watch, phone match in progress:** the Home screen offers Follow; the normal scoring screen then works.
- **Workout.** The Watch workout (heart rate, Health) belongs to the Watch's own match. When the Watch follows a phone match it starts a workout too (on by default; the existing Rules > Record workout switch turns it off).

### What does not replicate

- Phone-only display state: R/L partner swaps (`startingSidesSwapped`) stay per device in phase 1.
- Haptics, Voice Announcer and Live Activity are driven by each device from the state it has; the announcer speaks only on the device where the point was tapped, so it is never doubled.

### Rules and money

- The free demo counts a completed match once for life, shared as today; following a match is not starting one, so a free user can follow but a match started on either device still follows the existing limit.
- Mirroring is not behind Pro in phase 1 (decision for you; see below).

## Design: phase 2, sharing (outline only, own spec later)

- The same `LiveMatchState` is published to CloudKit (a record in a shared zone) by the device that is scoring, and read by followers through a `CKShare` invitation (invite link); followers see a read-only live view on phone and Watch.
- Needs: CloudKit sharing, a public or shared database, subscription push for updates, invitation UI, privacy text, expiry when the match ends. Followers must not be able to write.
- Likely behind Pro for the person sharing; a free viewer's limit is the existing "joining counts against the demo" idea in the backlog.
- Out of scope until phase 1 is on your devices.

## Testing

- Kit tests: revision ordering and tie-break, state round trip, adopt/ignore rules, finish-saves-once, conflict replacing the losing side, stale state ignored. All pure logic with fake transports, like the existing WatchSyncCoordinator tests.
- App tests: phone applying a received state, Home card, Live Activity fed from a mirrored state.
- Real devices only: delivery latency, `sendMessage` reachability on the court, background delivery, two devices scoring at once. The simulator pair cannot carry WatchConnectivity traffic (known), so the device checklist is yours, like the Watch sync one.

## Open decisions for you

1. **Newest-wins replacement** for conflicts, shown with an "Updated from the Watch" note. OK, or do you want one device to be the scorer with a handoff button?
2. **Follow, not auto-join.** The other device asks before it joins. OK?
3. **Pro or free** for mirroring your own devices. Recommendation: free (your own devices, no server cost); sharing with others is Pro.
4. **Watch workout on a phone-started match.** Offer it when following (recommended).

## Size and cost

About six tasks: (1) `LiveMatchState` + revision rules in the kit, (2) replication coordinator + transports on both sides, (3) phone: Home card, follow/adopt, Live Activity from mirrored state, (4) Watch: Home follow, adopt, (5) finish/cancel hand-off and save-once, (6) settings, copy, roadmap. Roughly 3 to 5 working sessions like today's. Built by sonnet subagents with reviews it is about 2 to 2.5 million tokens; done inline with light review about 40 percent of that. Recommendation: inline for tasks 1 and 5 (pure logic, tests first), a subagent for the UI tasks 3 and 4.
