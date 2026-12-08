# 0127. Quick play against bots: answers planned with the round, words from the validator

- **Status:** accepted; adds to ADR 0020 (a client event, `quickplay:bots`, and a `bot` flag on the snapshot's players) and to ADR 0123 (a rematch keeps the bots)
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **Quick play needs other people to show up.** A game starts once `QUICKPLAY_MIN_PLAYERS` (3) are connected; a lone player waits in the lobby, and with few players online that wait has no end.
- **Rounds are server-authoritative and all state is in Redis** (ADRs 0019, 0021): any pod serves any room, and whichever pod's sweeper gets a room's lease when its deadline passes advances it. A pod can die mid-round. Anything a bot does must survive that, so no bot can live in a pod's memory or a pod's timer.
- **The word lists live in the validator** (Postgres, loaded from `data/categories`, ADR 0014). The game image has none; the `apps/bots` image carries the files for its own simulated players.
- **Answers feed a data pipeline** (the `rb:answers` stream, then ingest and a rarity table): an answer's rarity comes from how often players give it. Answers a script picked would skew it.
- **The answer acknowledgement has an SLO** (`game_answer_ack_seconds`, ADR 0101), and the dashboards count answers and rounds.

## Decision

**A waiting quick-play player can fill the room's empty seats with bots and start now. The bots are players in the room's JSON in Redis; their answers for a round are decided when the round starts and written with it, in the same compare-and-set step.**

- **Where:** in the quick-play lobby, while the player waits, one button, "שחקו נגד בוטים" (play against bots). Not a choice before joining: the player gets matched with whoever is already waiting, and calls the bots only when nobody comes. The players already waiting in that room come along.
- **One client event, `quickplay:bots` (`{}`), reply `{ ok: true }`.** From a public room before round 1 (phase `lobby` or `countdown`). It adds bots until the table has **4 players** (at least one bot, never more than the free seats): a solo player gets 3. The phase becomes `countdown` with the deadline now, so the sweeper starts round 1 at once. Errors: `not_in_room`, `not_allowed` (a private room, or no seat free), `already_started` (a game that started without bots). Asking again once the bots are in does nothing, before or after the start, so a resend or a second player's tap is safe.
- **Closed to matchmaking in the same step:** `quickplay:join` refuses a room with bots (it opens or joins another), and the room's quick-play pointer is removed right after.
- **Bots are always shown as bots.** Each snapshot player has `bot: true|false`; the web UI tags every bot's name "בוט" (lobby, scores, votes, results, final ranking). Names come from a short playful list (`apps/game/src/bots.ts`), never a name a player in the room has.
- **A bot's answers:** when a round starts (`startRound`, under the room's lease), the pod asks the validator for a few random list words for the round's category and letter, one per bot plus two spares, and gives each bot a different one, or nothing (a miss, 15 % of the time: a strike, as for anyone). A bot left without a word, because the validator gave fewer words than bots or none, sits the round out with no strike: nobody chose that miss, and an outage shouldn't knock the bots out. While no person in the room is connected (a closed tab), there's no lookup at all, and the bots sit out the same way. The answers go into the room as `botAnswers: { round, answers }` in the compare-and-set that starts the round. The pod that evaluates the round, whichever it is, reads them from the room it already loaded. There are no submit times: clients never see who has answered before the deadline, so there is nothing to time.
- **Words come from the validator, `POST /v1/words`** (`{ category, letter, count }` → `{ words }`, up to 8 random words of the category with that first letter). One attempt, 1.5 s timeout; on any failure the bots sit that round out (no strike) and the game goes on. One source of truth for the lists, and no second copy to keep in step with each content load. No rarity in the reply yet: the rarity table doesn't exist. When it does, the endpoint can weigh its pick (common words for an easy bot, rare ones for a hard one) with no change to the game's side.
- **Bots count like any player inside a round:** their answers are validated, shared answers score 5, and they appear in the results and the standings. A bot can win.
- **Nothing waits on a bot:**
  - **votes:** bots never vote. In a game with bots, when no human other than an answer's author can vote on any unknown answer, there is no vote phase: those answers are rejected, as an answer nobody voted for is today. An answer the validator couldn't check (it was down) is rejected with no strike: in other rooms the vote covers an outage, and here nobody can vote. With a second human, the vote runs as usual, among the humans;
  - **the end:** in a game with bots, the game also ends once no human is still in it (all eliminated or left); a room that reaches a round's start with bots only ends there;
  - **leaving:** bots alone don't keep a room: when the last human leaves, the room is deleted, before or during the game. The host role never goes to a bot;
  - **a new game with the same players** (ADR 0123): the new private room gets the same bots (same names, new ids, fresh scores), so its host can start it at once.
- **Bots can't be spoofed:** a bot seat has no resume token in `rb:room:<code>:t`, so `room:resume` refuses it (`bad_token`); the engine also refuses a bot seat explicitly. No socket is ever bound to a bot.
- **Kept out of the data pipeline:** bots' answers never reach the `rb:answers` stream. The humans' answers in a game with bots do: they're real answers.
- **Metrics:** `game_answers_total` counts players' answers only; bots' answers go to `game_bot_answers_total{result}`. `game_bot_games_total` counts games started with bots, and `game_bot_word_lookups_total{outcome="ok"|"failed"}` the word lookups. The answer-ack SLO never sees a bot: bots never send `answer:submit`. `game_matchmaking_wait_seconds` observes humans only. `game_rounds_total` still counts every round.
- **Scripted, no model:** a word list lookup and a dice roll.

## Alternatives considered

| Option | Why not |
|---|---|
| Bots as Socket.IO clients (the `apps/bots` simulated players, run by the game) | A bot would live in one pod's memory: a pod dying mid-round takes its bots with it, and the next pod has nothing to resume them from |
| Each bot's answer sent on a timer during the round, through the same path as a player's | A timer in a pod is exactly the in-process state ADR 0021 avoids; and clients can't see who answered, so the timing buys nothing |
| The word lists baked into the game image | A second copy of the lists, out of step after every content load until the game image is rebuilt and promoted; a larger image; and the game would need the normalizer's rules to pick valid words |
| Bots vote (yes, or at random) | A vote that a script decides isn't the room's judgement; and it would make a solo player's unknown answers a coin toss |
| A separate "solo" game type | A second set of rules and screens for what is a quick-play game with filled seats |

## Consequences

- **Good:**
  - one person can play a whole game, at once, on any pod, through pod restarts;
  - no new state store, timer or process: the bots are fields in the room's JSON, under the same compare-and-set as everything else;
  - the players' answers, metrics and the SLO are unchanged; bots are counted on their own.
- **Bad / risks:**
  - a round in a game with bots starts after one more validator call (at most 1.5 s, usually a few ms);
  - a solo player's unknown answers are always rejected: nobody else can accept them;
  - during a rollout, a pod from before this change doesn't know `quickplay:bots`: it never acknowledges, and the client shows the "unavailable" note after its resend; a new pod takes the next tap. An old pod advancing a room with bots would treat the bots as players who never answer (strikes) for that round; `botAnswers` names its round, so a stale entry is never used for another round. An old pod can also move a room with bots back to the lobby before round 1 (it doesn't know they're there): the next tap on the button starts it again;
  - an old validator (without `/v1/words`) answers 404: the bots sit those rounds out (no strike), and `game_bot_word_lookups_total{outcome="failed"}` shows it. Game and validator are promoted together and synced apart, so this happens in most rollouts of this change, for a few minutes.
- **Follow-ups:** bot difficulty from the rarity table, once it exists.

## How we'll know it was right

The browser tests play one player alone against bots to the final ranking, with every bot tagged. The integration test kills the pod that started a round mid-round, and another pod scores the bots' planned answers and plays the game to its end. `game_bot_games_total` shows the feature in use; `game_bot_word_lookups_total{outcome="failed"}` stays at 0.
