# Live match mirroring: device checklist

For you, on a real iPhone and Apple Watch (the simulator pair cannot carry WatchConnectivity traffic). Install the TestFlight build on both and open the Watch app once. Report anything that does not match; the Console log category is `WatchSync` on both devices.

## Starting and following

1. **Phone starts, Watch follows.** Start a doubles match on the iPhone with two saved players. Raise the Watch and open Server Two: Home shows "Match on your iPhone" with the score. Tap Follow. The scoring screen shows the same names and score. A workout starts (Health permission the first time).
2. **Watch starts, phone follows.** End that match. Start one on the Watch (type a new name for one player). On the iPhone, Home shows "Match in progress on your Watch" within a few seconds. Tap Follow: it opens on Play with the same score and names.
3. **Not now.** Start a match on one device, tap Not now on the other, score a few points: it is not offered again for that match.
4. **Never joins by itself.** A match in progress on one device must not appear on the other until Follow is tapped.

## Scoring on either device

5. Tap points on the Watch: the phone updates within about a second while the phone app is open. Tap points on the phone: the Watch updates when the Watch screen is on (raise the wrist). Note how long each takes and whether the Watch with the wrist down catches up when raised.
6. Undo on one device undoes it on the other. A score correction on the phone shows on the Watch.
7. The phone does not buzz for a point tapped on the Watch; it does for one tapped on the phone. With the Voice Announcer on and the scoring screen open, the phone speaks a Watch-scored point.
8. **Both at once.** Tap a point on both devices at the same moment: they end up with the same score, and one device shows "Updated from the Watch" or "from the iPhone" for a few seconds.
9. **Game over and Switch sides.** Finish a game on one device: both show Game Over, and Next Game / Continue on either one closes it on both. In the deciding game, cross 6 points: both show Switch sides, and OK on either one closes it on both. Neither changes the score.

## Ending

10. **Finish on the Watch** (deciding point, then Done). The phone's copy disappears and the match appears in History once. The Watch workout is saved to Health.
11. **Finish on the phone** (deciding point, then Finish Match, with the Watch following). The Watch returns to Home and the workout is saved. The match is in History once, and the free-demo counter counts it once.
12. **Undo the deciding point on the other device** before finishing: the match reopens on both and the workout resumes.
13. **Cancel** on either device (End Match / Cancel Match): both end, nothing is saved, the Watch workout is discarded.
14. A name typed on the Watch for a match the phone finishes shows up as a saved player on the phone, linked to the match.

## Away, asleep and relaunch

15. Score a few points on the Watch with the phone out of range (or in airplane mode), then reconnect: the phone catches up, and nothing is lost.
16. Force-quit the Watch app mid-match, reopen it: the match carries on and the phone is still in step. Force-quit the iPhone app and reopen: same.
17. With the phone locked, start a match on the Watch, then unlock and open Server Two and tap Follow: the Lock Screen Live Activity starts. After that it updates on every point even with the phone locked.

## Settings

18. Settings > Apple Watch shows the new explanation under the layout picker.

## Following automatically and the notification (added 2026-11-28)

19. The first time you open Server Two after this update (with the Watch app installed), it asks to send notifications. Allow it.
20. **Phone app closed, automatic on** (Settings > Apple Watch > Follow Watch Matches Automatically, the default). Start a match on the Watch: within a few seconds the phone shows "Following your Watch match". Tap it: the app opens on the scoreboard and the Lock Screen Live Activity starts.
21. **Phone app closed, automatic off.** Turn the switch off, start a match on the Watch: the notification says "Match on your Watch" with Follow and Not Now (press and hold it, or swipe down on it, to see the buttons). Follow opens the scoreboard; Not Now leaves the phone out of that match.
22. **Phone app open.** No notification: with automatic on, the phone goes to the scoreboard by itself; with it off, Home shows the card.
23. **A match under way on the phone.** Start one on the phone, then another on the Watch: the phone keeps its match and offers the Watch's (never switches by itself).

