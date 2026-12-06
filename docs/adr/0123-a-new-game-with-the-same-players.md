# 0123. A new game with the same players, from the final ranking

- **Status:** accepted; adds to ADR 0020 (a client event, `room:rematch`, and a `rematch` field in the room snapshot)
- **Date:** 2026-12-06
- **Deciders:** platform owner

## Context

- **When a game ended, playing again meant starting over.** The end screen had one action, "למשחק חדש" (a new game): it left the room and went home. One player opened a new room, read its code aloud, and the others typed it in. Friends at a table do that after every game.
- **Players don't all decide at once.** Some tap at once, some look at the ranking first, some put the phone down, and some leave. Any design has to cope with a part of the room accepting, with two players tapping in the same instant, and with taps that reach different pods.
- **All room state is in Redis, changed only by compare-and-set** (ADR 0019), and any pod serves any room. So "which new room do they go to" has to be decided in Redis, not in one pod's memory.
- **Quick-play games are between strangers**, matched by the game, with no room code anyone saw.

## Decision

**The first player to ask opens an ordinary private room and hosts it; everyone after joins that room. The ended room records it.**

- **One client event, `room:rematch` (`{}`).** Only from a room whose phase is `ended`, by a player still in it (`not_allowed` before the end, `not_in_room` for a player who left). The reply is a seat in the new room, as `room:create`'s: `roomCode, playerId, token, state`. The connection moves to it; the player's seat in the ended room stays (see below).
- **The ended room holds `rematch: { code, moved: { oldPlayerId: newPlayerId } }`.** The first to ask opens a private room (the engine's own `room:create` path) and writes its code into the ended room with a compare-and-set; the next ones join that code (the `room:join` path). The snapshot shows the moved players' ids (`rematch: { players }`), so the end screen shows who is already waiting there, and its button says "להצטרף למשחק החוזר" (join the new game) instead of "משחק חוזר עם אותם שחקנים" (a new game with the same players).
- **Races end in one room.** Two players on two pods can both read an ended room with no `rematch` yet and both open a room. Only the write whose room matches what the ended room holds succeeds; the other player's room is deleted, and that player tries again and joins the winner's (at most 5 tries, then `busy`). The unit tests force this race, and the integration test runs it on two pods against Redis.
- **Asking twice is safe.** A second ask from a player already moved (a lost acknowledgement, a second tab) returns the same seat in the new room with a new token, as `room:resume` does. On one connection, a second ask while the first is in flight waits for the first. A player who moved and then left the new room's lobby gets a new seat in it, as on a first ask.
- **The moved seat stays in the ended room**, marked disconnected, not as a player who left: the ranking still shows everyone, each who moved tagged "במשחק החוזר" (in the new game), so the others see who went.
- **When only some accept:** the new room is an ordinary private room, so the usual rules apply. Its host (the first to ask) starts it once 2 or more players are in it, without waiting for the rest. A player who asks after it started gets `already_started`, and the end screen says so and offers "למשחק חדש". One player alone in it waits, shares its code, or leaves; if everyone leaves it before it starts, the room is deleted (as any private lobby), and the next player to ask opens another.
- **Who can accept, and until when:** any player still in the ended room, including one who disconnected and resumed, until the ended room expires (`LOBBY_TTL_SECONDS`, 600 s by default, counted from its last change). A player who left the ended room can't.
- **Others can join the new room by its code**, as any private room. A nickname someone took there is numbered for the player who arrives second ("רותי 2"), as in quick play, instead of refusing them.
- **Quick play:** a rematch from a quick-play game opens a *private* room, hosted by the first to ask. Quick play doesn't send new players to it. The players had already played together, and each chose to go on.
- **Metric:** `game_rematches_total{outcome="opened"|"joined"}`.
- **The web UI:** on the end screen, the rematch button (ink, the main action) with who is waiting under it, and "למשחק חדש" (home) as the second action. The bots don't use it.

## Alternatives considered

| Option | Why not |
|---|---|
| Restart the same room (reset scores, phase back to lobby) | Everyone in it is in the new game, including players who wanted to leave or put the phone down; their missing answers would strike them out. And an old client still showing the final ranking would suddenly be in a lobby |
| Every player votes, and the new game starts when all accept | One player who leaves or doesn't answer blocks everyone. A timeout adds a new phase, new timers, and still leaves the question of what happens to the ones who didn't answer |
| The host decides for everyone (a "play again" for the host only) | In quick play there's no host anyone chose, and in a private room the host may be the one leaving |
| The client opens a new room and sends its code to the others through the ended room | Two clients would race to open rooms with nothing to decide which wins; the server would still need to record the code, which is this design with the decision on the client |

## Consequences

- **Good:**
  - one tap to play again, no code typed; works the same whoever taps first and on whichever pod;
  - the new room is an ordinary private room: start, join, resume, leave and the end behave as they already do, and the tests for them cover it.
- **Bad / risks:**
  - a rematch costs one more write to the ended room and one read before it, on top of a create or a join;
  - during a rollout, a pod from before this change doesn't know `room:rematch`: it never acknowledges, so the client sends it twice (6 s each) and then shows the "unavailable" note, about 12 s after the tap; tapping again works once the connection is on a new pod. Old pods keep the `rematch` field when they change the room (they spread it), and old clients ignore it;
  - the old seat stays marked disconnected in the ended room. A player who reloads before the new seat is saved resumes there, and asking again returns the same new seat.
- **Follow-ups:** none.

## How we'll know it was right

The browser tests play a game to the end, and both players go into one new room by the end screen's button, without typing its code, and start it. `game_rematches_total` shows players using it, and `busy` doesn't show up for it in the logs.
