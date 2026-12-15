# 0169. Answer events carry the validator's key the answer was scored with, as a last field the players never see

- **Status:** accepted
- **Date:** 2026-12-13
- **Deciders:** platform owner

## Context

- **Rarity counts words, not spellings:** "ישראל", "יִשְׂרָאֵל" and a one-letter typo of it are one answer to the validator, which matches them through its comparison keys (`native/hebrew-normalize`, ADR 0015). The rarity job must count them as one too.
- **The game already has that key:** for each answer it checks, the validator returns the key it matched (the list entry's, for a valid answer), and the game groups a round's identical answers by it. Without the validator, it falls back to a coarser key of its own, `~` and the filter's form of the answer. The key is kept with the round's results in Redis, and isn't in the answer events of ADR 0148.
- **Ingest could compute keys itself,** but only with the same build of `hebrew-normalize` and the same word lists as the validator that scored the round: keys differ between builds (ADR 0152), and a valid answer's key is its list entry's, not its own.
- **What the game sends players is public:** the room snapshot goes to every player in the room, and a key adds nothing they need.

## Decision

- **Each answer event gains a last field, `key`:** the validator's key the answer was scored with. It is `""` when there is none: a blocked or empty answer, an answer scored while the validator was down (the game's `~` fallback is another kind of key, so it isn't sent), and every event from a game pod older than this change. The field's order and the others are unchanged (ADR 0148), so a reader that ignores fields it doesn't know reads old and new events alike.
- **The key stays out of everything players get:** the round's results keep it in Redis, and both the room snapshot and the `round:results` event drop it (`playersResult`).
- **Ingest keeps only the keys that aren't the player's own text** (ADR 0168): a valid answer's key is its word-list entry's, public text, and is stored; an answer the room voted for keeps its key only when it's Hebrew letters alone; every other answer's key, an invalid one included (the player's text, normalized), is stored empty.
- **One contract sample, `apps/ingest/testdata/answer-event.json`:** the game's tests check its events have exactly that sample's fields, and ingest's tests parse that sample. A change on either side fails the other's tests.

## Alternatives considered

| Option | Why not |
|---|---|
| Ingest normalizes the answer itself, through cgo | A second build of the library to keep in step with the validator's; a valid answer's key is its list entry's, which ingest doesn't have; and an answer from before a library change would get the new build's key. |
| The rarity job asks the validator for each stored answer's key | Ingest would have to keep the answer as typed, and the key could differ from the one the round was scored with. |
| Send the key to players too | They don't need it, and an invalid answer's key is another player's text, normalized. |
| Send the key only for valid answers | The game groups every answer by its key, and a voted answer needs its own; what to keep is the store's decision, made once in ingest. |

## Consequences

- **Good:** rarity counts the same answers the validator matched as one, with the very key the round used; ingest stays a plain Go service, no cgo; the event's other readers are unaffected.
- **Bad / risks:** answers scored during a validator outage, and every event from older game pods, have no key: the rarity job must count them apart or leave them out. A key is tied to the library build that made it (ADR 0152): the rarity job must not compare keys across a build change without accounting for it.
- **Follow-ups:** the rarity job decides how it groups keys from different builds (its own issue).

## How we'll know it was right

- The share of stored rows with an empty key for valid answers stays near 0 while the validator is up.
- Revisit if the rarity job needs the answer itself, or a key from another build.
