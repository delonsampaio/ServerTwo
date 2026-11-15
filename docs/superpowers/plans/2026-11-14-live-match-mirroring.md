# Live match mirroring: implementation plan

Spec: `docs/superpowers/specs/2026-11-14-live-match-mirroring-and-sharing-design.md`. Tests first. Nothing is pushed until the owner says so.

| # | Task | Status |
|---|------|--------|
| 1 | Kit: `LiveMatchState`, `StateVersion`, decision rules, `EndedMatchIDStore`, `PickleballMatch.apply` in place | done (`LiveMatchStateTests`) |
| 2a | Kit: `saveCompletedMatch` idempotent by id | done (`MatchRepositorySaveOnceTests`) |
| 2b | Match id created at start on both devices (in `MatchSnapshot`, kept through a relaunch) and used by every save; phone finishes idempotently and counts once | done (`MatchIDTests`, `ActiveMatchControllerTests`) |
| 2c | Phone `ActiveMatchInfo` keeps players as `SyncedPlayerRef`, resolves or creates saved players at save (moves into task 5, where the phone first adopts a Watch match) | moved to 5 |
| 3 | Kit: `LiveMatchReplicator` (closure transport, tested with two devices joined by queues); `PhoneStateContext.liveMatch` and `WatchStateContext` merge the live match into the existing contexts; both transports send it (immediate message when reachable, plus the context) and receive it | done (`LiveMatchReplicatorTests`, `LiveMatchWireTests`; both apps build; not yet hooked to any screen) |
| 4 | Watch: `StandaloneMatchSession` follows, adopts and applies a received state (prompts worked out locally, lifecycle events, remote undo of the deciding point, remote finish and cancel, relaunch); `LiveMatchStateStore` keeps the shared version across a relaunch; Watch app wiring, Follow card on Home, "Updated from the iPhone" note | done (`StandaloneMatchSessionLiveTests`, 16 two-device scenarios; Watch Debug and Release build; Follow card checked in the simulator; not yet tried with a real phone) |
| 5 | Phone: `ActiveMatchController` broadcasts, offers, follows, applies in place, ends and cancels remotely, keeps players as references (`resolvePlayers` creates saved players for names typed on the Watch), resumes with its shared version; Home follow card, switch to Play on follow, "Updated from the Watch" note, no haptic for Watch points; MyApp wires the transports | done (`ActiveMatchControllerLiveTests`, 13 tests with a real controller and a real Watch session; whole phone unit target passes; Home card checked in the simulator; not yet tried with a real Watch) |
| 6 | Live Activity: the one retry is not spent while the app is inactive (`isAppActive`); mirrored updates reach a running activity from a background wake | done (`LiveActivityControllerTests`) |
| 7 | Ended and cancelled states, ended-id list, cancel on either device, offers withdrawn when a match ends | done (tests on both sides) |
| 8 | Settings text, device checklist (`2026-11-14-live-match-mirroring-device-checklist.md`), roadmap | done; the checklist is for the owner |
