# 0121. The last round's results get their pause before the game ends

- **Status:** accepted; changes when ADR 0020's `game:end` push is sent (after the last round's results phase, not with its results)
- **Date:** 2026-12-06
- **Deciders:** platform owner

## Context

- **Players never saw the last round's results.** Every other round goes `round` → (`voting`) → `results` for `RESULTS_SECONDS` → the next round. After the last round, the game wrote `phase: "ended"` in the same step as the round's results, and sent `round:results` and `game:end` back to back.
- **The server did send them:** `round:results` and the snapshot's `lastResults` carried the round. But the web UI picks its screen from the phase (`apps/web/src/App.tsx`), the phase was already `ended`, and the final ranking replaced the results before they were ever drawn. The bots read `round:results` as an event, so they never noticed.
- **The phase is the truth for every client** (ADR 0020): a phone that reloads, a client that resumes on another pod, and the bots all render from the snapshot. A fix that only the web UI knows about (showing `lastResults` for a while on the end screen) would be lost on a reload and missing from every other client.

## Decision

**The last round gets a `results` phase like every other round. When it ends, the sweeper ends the game instead of starting another round.**

- `finish` (`apps/game/src/engine.ts`) always writes `phase: "results"` with a `RESULTS_SECONDS` deadline, the round's `lastResults`, and `winners: null`. It sends `round:results` as before.
- At that deadline the sweeper calls `endGame` when `isGameOver` holds (the last round was played, or at most one player is still in the game), and `startRound` otherwise. `endGame` writes `phase: "ended"`, no deadline, and the winners from the final totals, then sends `game:end` and the snapshot. `lastResults` stays the last round's.
- The game-over rule is checked at the end of the pause, not at the end of the round. If players leave during the pause and one is left, the game ends there instead of playing a round with one player.
- The web UI shows the last results like any round's, with "זה היה הסיבוב האחרון" and "הדירוג הסופי בעוד" over the timer (`isFinalResults` in `apps/web/src/phase.ts` applies the same rule to the snapshot, only to name the wait). The fake game (`tests/fake-game`) does the same.

## Alternatives considered

| Option | Why not |
|---|---|
| The web UI shows `lastResults` on the end screen, or holds the results screen for a few seconds after `ended` | A client-side timer: lost on a reload or a resume, different on every client, and the bots and the fake would keep the old flow |
| A new phase, `final_results` | Old pods in a rollout treat an unknown phase with a deadline as a stray deadline and drop it: the room would never end. `results` is a phase every version advances |
| A flag on the room, "this results phase is the last", set when the round ends | The rule can be checked when the pause ends, where it also catches players who left during it. The client computes the same rule only to label the timer |

## Consequences

- **Good:**
  - every round, the last one too, shows its answers, verdicts and points to everyone, on any client, after a reload too;
  - a game whose players leave during a pause ends there instead of playing a one-player round.
- **Bad / risks:**
  - a game lasts `RESULTS_SECONDS` longer (5 s by default), and `game:end` comes that much later. The bots wait for it (their game timeout has room), and so do the browser tests;
  - **during a rollout,** an old pod's sweeper that advances a room in its last results pause starts another round (old code starts a round from any `results` phase), so a game can get one round more than `MAX_ROUNDS`. It needs the old and new pods sweeping at once, which lasts seconds with `maxSurge: "100%"` (ADR 0106); the extra round then ends the game normally;
  - an old web UI (a cached page) shows the last results with "הסיבוב הבא בעוד" over the timer until the end screen comes. Harmless.
- **Follow-ups:** none.

## How we'll know it was right

Players see the last round's results before the ranking (the browser tests check it on both players' screens), and the bots' games still end with scores that add up. A game with more rounds than `MAX_ROUNDS` outside a rollout would mean the end check is wrong.
