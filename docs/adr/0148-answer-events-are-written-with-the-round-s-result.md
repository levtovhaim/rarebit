# 0148. Answer events are written with the round's result, each with an id ingest keeps one row per

- **Status:** accepted; adds to ADR 0019 (one more write in the room's compare-and-set script)
- **Date:** 2026-12-10
- **Deciders:** platform owner

## Context

- **Scored answers go to the `rb:answers` stream** for the data pipeline: ingest will read it into Postgres, and the rarity job computes from what ingest stored (#296). Bots' answers (ADR 0127) and the synthetic canary's (ADR 0140) stay out of it.
- **The game wrote them in a second step.** `finish()` wrote the round's result with the room's compare-and-set script, then called `appendAnswers`, one `XADD` per answer, as best effort. A pod that died, or a Redis connection that dropped, between the two steps lost that round's entries for good: the round was already scored, so no pod would score it again.
- **Nothing made an entry unique.** The stream's own ids are Redis's (time-based), so an ingest worker that reads an entry twice (a crash before it acknowledges, a replay) can't tell a repeat from a new answer.

## Decision

- **The round's entries are written by the script that writes its result.** `store.updateRoom` takes an optional `record` callback: the entries for the room it's about to write. With entries, the compare-and-set script appends them (`XADD rb:answers MAXLEN ~ 100000 *`) in the same step as the room. A write that doesn't land (another pod changed the room) appends nothing; one that lands appends them all. Redis runs a script whole, so no pod or connection failure separates the two.
- **The entries come from the room as written** (`answerEvents` in `apps/game/src/engine.ts`): its `lastResults`, without bots' lines, and none for a synthetic room.
- **Each entry has an `answer_id`, `<room>:<round>:<player>`,** its first field. A room scores a round once, and a player id is new for every seat, so the id is unique per answer even when a room code comes back later. Ingest upserts on it: one row per id.
- **A stream that refuses an entry doesn't hold the round up.** The script appends with `redis.pcall`, after the room's write: if the stream refuses (a key of another type), the room is written all the same and the script returns the error, which the game counts in `game_redis_errors_total` and logs (`couldn't append answers to the stream`). The game is what players see; the stream is a record of it.
- **The fields and their order are documented** in the game's README → State in Redis: `answer_id`, `room`, `room_type`, `round`, `category`, `letter`, `player`, `answer`, `verdict`, `points`, `at`.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep two steps, retry the append | A retry can't run once the pod is gone, which is the case that loses entries; and a retry after a lost reply writes the entries twice |
| `MULTI`/`EXEC` with the room's write | The compare-and-set reads the room and decides inside Redis; a transaction can't branch on what it read without `WATCH`, which means another round trip and its own retry loop beside the script's |
| The answer id as the stream entry's id | Stream ids must be `<ms>-<seq>` and increase; they can't be chosen from room, round and player |
| `redis.call` for the append, so a refused entry fails the whole write | A stream key of the wrong type would stop every round in every room; a Lua error after the room's `SET` also doesn't undo the `SET`, so the room would move without the pod knowing |
| A hash of room, round and player as the id | Opaque in a log or a query for nothing: the plain form is short and already unique |

## Consequences

- **Good:** no round loses its entries to a pod or connection failure; ingest can be at-least-once and still store each answer once; the entries match the result players saw, since they're built from the room that was written.
- **Bad / risks:** the room's script now does the stream's work too; a round's entries are at most 8 short entries, so the script stays short. An entry the stream refuses is still lost, now counted.
- **Ingest (#296)** must upsert on `answer_id`, not insert.
