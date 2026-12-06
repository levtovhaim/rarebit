# 0122. The game hands back the answer a player locked in

- **Status:** accepted; adds to ADR 0020 (`answer:submit`'s acknowledgement carries the answer as stored; `room:resume` and `room:sync` replies carry `myAnswer`)
- **Date:** 2026-12-06
- **Deciders:** platform owner

## Context

- **A player couldn't see clearly which answer counted.** After sending, the round screen showed a small grey line, `נשלחה: …`, under a field that still held what they typed. The line showed the text as typed, not as the game stored it (the game trims it, collapses spaces and cuts it to 64 characters). It said nothing about whether the answer was the one that counts, and players who kept typing couldn't tell the sent answer from the draft.
- **A reload lost it.** The answer lives in Redis (`rb:room:<code>:a:<round>`), but the page kept the sent text only in memory. After a reload, a dropped connection or a move to another pod, the round screen showed no answer, though the game still held one. The player had to guess, or send again.
- **The room snapshot is the same for every player** (ADR 0020): it can't carry one player's answer without sending every answer to everyone before the round ends.

## Decision

**The game tells each player, and only that player, the answer it holds for them.**

- **`answer:submit`'s acknowledgement is `{ ok: true, answer }`:** the answer as stored. The client shows that text, not the one it sent.
- **`room:resume` and `room:sync` replies add `myAnswer`:** `{ round, answer }` while the room's round runs and the player has an answer in it, else `null`. Replies go to the asking socket only, so no other player sees it.
- **Read best effort.** `lockedAnswer` (`apps/game/src/engine.ts`) reads the round's answers hash after the resume has already rotated the token; if that read fails, the reply carries `myAnswer: null` instead of an error. An error there would leave the client with an old token the game no longer accepts, and the player would lose the seat.
- **"Did you mean …?" is looked up for the stored answer**, and `answer:suggest` names it, so the offer matches the text shown.
- **The web UI shows the answer locked in** above the field: the exact text in ink, `✓ נקלטה` (a mark and a word, not a colour), and "you can change it until the time is up", then "this is the answer that counts" when the time is up. The field empties once the answer is taken, so the draft and the answer locked in never look alike. After a reload, a reconnect or a resync, the reply's `myAnswer` shows it again.
- The fake game (`tests/fake-game`) replies the same way. A blocked answer comes back to its own player only, as stored; the others, the results and the stream still never see its text.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the sent answer in `localStorage` | It shows what this page sent, not what the game holds: an answer sent from another tab, or one whose acknowledgement was lost, would be wrong. And it outlives the round, so it needs its own clean-up |
| Put each player's answer in the room snapshot, masked for the others | The snapshot is one message sent to the whole room (ADR 0020); masking per player means one snapshot per player on every change |
| A new event, `answer:mine`, pushed on resume | A reply is already there and arrives in order with the state it belongs to; a separate push could arrive before the state, on a page that has no round yet |

## Consequences

- **Good:**
  - the player sees the exact answer that counts, and sees it again after a reload, a dropped connection or a pod going away;
  - an old web UI ignores the new fields; a new web UI talking to an old game shows the text it sent, as before.
- **Bad / risks:**
  - a resume or a resync mid-round reads one more Redis hash (at most 8 fields): one extra round trip on a path that already does several;
  - the bots don't read the new fields, so the load tests don't exercise them; the unit, integration and browser tests do.
- **Follow-ups:** none.

## How we'll know it was right

The browser tests find the answer locked in, with its exact text, after every answer in every game, and again after a reload while the round runs. No player reports an answer they didn't see counted.
