# 0131. Leaving a game in progress

- **Status:** accepted; changes ADR 0020's `room:leave` during a game (the seat is given up for good, its token dropped) and adds to ADR 0123 (a seat given up from the final ranking can't move to the new game)
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **Once a game started, there was no way out of it on the screen.** The lobby had "יציאה מהחדר" (leave the room) and the final ranking had "למשחק חדש" (a new game), but a round, the vote and the results had nothing: a player who had to go closed the tab. The seat then stayed in the game, disconnected, and collected a strike every round until it was eliminated. A reload put the player back into a game they had walked away from.
- **`room:leave` existed** (ADR 0020): before the game it removed the player, during it it marked them `left`. But their resume token still worked, a leaver could still win on points, their answer stayed in a running vote, and a vote that only they could have voted in waited out its full time.
- **Games with bots** (ADR 0127) end once no person is in them, but only when the next round's results are scored: bots played the rest of the round to an empty room first.
- **All room state is in Redis, changed by compare-and-set** (ADR 0019); any pod's sweeper advances any room. Whatever a leave changes has to be in the room's one write, so the pod that scores the round next sees it.

## Decision

**Leaving gives the seat up for good. The game goes on without it, nothing waits for it, and a room with no person left ends at once.**

- **The token goes with the seat.** Every `room:leave` deletes the player's token hash (`rb:room:<code>:t`). `room:resume` with it gets `bad_token`, as for any unknown token, and the web goes to its "can't get back to the room" screen; the web also forgets the seat in `localStorage`, so a reload goes home. Asking again does nothing.
- **During a game (round 1 to the last round's results):** the player is marked `left` and disconnected, in the same compare-and-set as the rest:
  - **No strikes and no waiting.** Only active players (not eliminated, not left) are scored, so the rounds after the leave give them nothing. Their answer for the running round isn't scored either. In a vote, their own answer leaves it at once. If that leaves nothing that someone still in the room can vote on (their own answer, or they were the only one who could vote on the others'), the vote's deadline becomes now and the next sweep, on any pod, scores the round. Votes they already cast still count. An answer that got no vote and that nobody still in the room could vote on is rejected, as one nobody voted for is, but one the validator couldn't check costs no strike, as in a game with bots (ADR 0127). There are no ready checks, and a rematch (ADR 0123) waits for no one.
  - **A leave that lands while a sweep scores the round** (the sweep read the room before it) counts as if it had landed first: the sweep's own compare-and-set takes the leaver's answer out of the vote it opens, opens it with its deadline now if nobody still here can vote, and scores the results without them, against the room as it writes it.
  - **Points:** they keep the points they won, and show in the ranking with them, after everyone who stayed, tagged "יצא/ה" (left). **They can't win:** the winners come only from those who stayed. The points they already won were shown and shaped the shared answers of their rounds, so they stay. But a player who leaves while ahead should not take the win from someone who played to the end.
  - **The host role** moves to the first person still in the room, never to a bot, as in the lobby. Once the game started the host has no power left (only `game:start`, lobby only; a started room takes no `room:join`; a rematch is hosted by whoever asks first), so this only keeps the field meaningful.
  - **The last person:** when no person is left in the room (only bots, or everyone left), the room is deleted at once with its token hash and its deadline entry, and closed in quick play. A sweep that comes for it finds nothing, so no bot plays another second. Its answers and votes hashes expire on their own TTL.
- **Before the game** (lobby, countdown): as before, the player is removed from the room, and the host role moves on.
- **From the final ranking** (`ended`): the player isn't marked `left`. They stay in the ranking exactly as they finished, the winner still a winner, only disconnected, as a seat that moved to a rematch does. The room's write marks the seat given up (`gaveUp`, never sent to clients), and its token is deleted: it can't be resumed or move to a rematch (`not_in_room`), even by a resume or a rematch from another tab that crossed the leave. The room expires as before (`LOBBY_TTL_SECONDS`). Earlier, the web filtered `left` players out of the ranking, so a player who tapped "למשחק חדש" vanished from the others' final ranking.
- **Protocol additions:** the `standings` of `round:results` and `game:end` carry `left` for each player. A `vote:cast` on an answer that left the vote gets `not_found`, which the web ignores.
- **Metric:** `game_leaves_total{when="lobby"|"game"|"ended"}`, counted once per seat given up.
- **The web UI:** "יציאה" (leave), a quiet text button 44 px tall at the end of the top line of every game screen (a round, the vote, the results, the final ranking), away from the answer field and the clock at the bottom. During a game it opens a confirmation, "לצאת מהמשחק?" (leave the game?), a native modal `<dialog>` at the bottom of the screen: the points stay in the ranking, there's no coming back and no winning; alone with bots, the game ends. "להמשיך לשחק" (keep playing) is the first button and has the focus, Escape keeps the seat too. The dialog sits above the screens, so the game going on behind it (a new phase) doesn't close it. It closes by itself once the game ended. The reconnect banner's "לדף הבית" (home) asks through the same dialog instead of the browser's `confirm`. During a reconnect, leaving waits for the seat to be resumed and leaves from there, at most 5 s, then goes home anyway. Unless the game said yes, the web then replaces its connection with one that holds no seat: the game sees the seat disconnect, and nothing still on its way on the old connection (a late reply, a leave sent again) can reach a seat taken next. The game, for its part, unbinds a connection from a seat only if it's still the seat that left.

## Alternatives considered

| Option | Why not |
|---|---|
| A leaver forfeits their points (score 0) | The points were won in front of everyone, and they shaped other players' points (a shared answer scores 5). Zeroing them rewrites rounds already shown |
| A leaver keeps everything and can still win | Leaving while ahead would end the game for the others with a winner who wasn't there. Ranking them last and out of the win keeps their points visible without rewarding the exit |
| Leaving the final ranking marks the player `left` too | They finished the game: marking them left would drop the winner from the others' ranking after the fact |
| Keep the token, only mark `left` | A reload or a second tab would resume into a game the player chose to leave, and the server would have to refuse every action one by one. Deleting the token makes "gone" one rule: the seat can't be resumed |
| The vote always waits its full time | A vote with nothing left that anyone can vote on is a pause with no purpose; with bots, the only person gone, it would hold a dead room for the vote's seconds |
| The bots play the round out after the last person leaves | Nobody sees it, and it costs a sweep, a validator call per answer and a results write for an empty room |

## Consequences

- **Good:**
  - a player can leave from any screen of a game, with one confirmation, and stays gone: no strikes collected by an empty seat, no reload back into a game;
  - nothing waits for someone who left, and a room with only bots ends at once instead of after the round;
  - the final ranking shows everyone who played, including who left and when it didn't matter (after the end).
- **Bad / risks:**
  - during a rollout, an old pod doesn't delete the token on leave, and an old web client filters leavers out of the ranking. Both only show the old behavior;
  - a leave that can't reach the game (no reply within 5 s, or an error) leaves the seat as a disconnected player, as closing the tab does: it collects strikes until it's eliminated or the game ends;
  - a vote opened by a sweep that crossed a leave can show for a moment with nothing in it: its deadline is already past, and the next sweep scores the round.
- **Follow-ups:** none.

## How we'll know it was right

The browser tests leave mid-game (the other player plays to the final ranking and sees the leaver ranked last, tagged) and leave a game with bots (the seat can't be resumed). The integration test leaves on one pod, and another pod's sweeper scores the round without the leaver; the engine's tests land a leave between a sweep's read and its write. `game_leaves_total{when="game"}` shows how often players use it.
