# 0050. "Did you mean …?" right after an answer is sent: the closest list word, within two edits

- **Status:** accepted
- **Date:** 2026-11-28
- **Deciders:** platform owner

## Context

- **Players lose points to spelling the matcher can't see.** It forgives a missing or extra ו or י, and one typo in a word of four letters or more (ADR 0013, native/hebrew-normalize). It doesn't forgive two mistakes, or a different spelling of the same sound.
  - Prod's answer stream on 2026-11-28 had נורבגיה for נורווגיה (ב for וו), ממוטה for ממותה, and ובולבו for וולוו.
  - Such answers go to the room vote, where the result depends on who's in the room, or score nothing.
- **A round is 20 seconds,** and an answer can be resent until the deadline; the last one counts (ADR 0020). So a player can still fix a mistake if they hear about it right away.
- **Suggestions reveal list words.** The lists are public in `data/`, so this is about fairness, not secrecy: typing guesses during a round to fish for answers must not pay off.
- **The validator's request pool is shared.** Validation decides every round's results; a lookup that's only nice to have must never make it wait (ADR 0015).

## Decision

**When a player sends an answer that matches nothing, the game offers the closest list word in a separate event, `answer:suggest`, sent to that player only, after the answer is acknowledged.** The player's phone shows "האם התכוונתם ל־X?" with **כן, לתקן** (resend X as the answer) and **לא, להשאיר את שלי**.

- **The validator: `POST /v1/suggest`,** with the same body as `/v1/validate`. It answers `{"suggestion": "<entry>"}` or `{"suggestion": null}`.
  - Only for an answer that's `unknown`: a valid answer needs no suggestion, an invalid one (wrong letter, empty, too long) gets none.
  - The closest entry by edit distance (insert, delete, replace, or swap two neighbours: one edit each), among entries with the same first letter.
  - At most **two edits from five letters on, one for a four-letter answer,** none for shorter ones. One edit is already a typo match from four letters on, so a suggestion starts where the matcher stops. Short words have too many neighbours to guess which was meant.
  - Ties go to the entry first in alphabetical order, so the answer is the same on every replica.
  - **At most four lookups at once per replica, 800 ms each.** Past either limit it answers 503 (`busy`, `timeout`) and the game shows nothing. The rest of the request pool stays free for validation.
  - A counter, `validator_suggestions_total{outcome}`: `suggested`, `none`, `busy`, `timeout`.
- **The game:** `answer:submit` is acknowledged as soon as the answer is stored, `{ ok: true }` as before. Then it looks up a suggestion, with a 1 s timeout and no retry, and emits `answer:suggest` `{ round, answer, suggestion }` if there is one.
  - The answer counts whatever happens. A failure, a timeout or a validator without the endpoint (404 during a rollout) just means no offer, counted as `failed` in `game_answer_suggestions_total{outcome}`.
  - **Per connection and round: at most three lookups, one at a time, and one offer.** No lookup for an answer under four Hebrew letters, one the offensive-word filter blocks, or one sent in the round's last second (the offer would come too late to act on). An answer that isn't looked up doesn't count toward the three.
  - **Per pod: at most 16 lookups in flight;** past that, answers aren't looked up (`skipped`).
  - A suggested word the filter blocks is dropped. No list word is blocked today (a test checks every list), so this only guards future content.
  - `game_answer_suggest_seconds` times each lookup.
- **The web UI** keeps an offer only for the answer it sent last, in the round on screen; a late offer for an older answer is dropped. The offer stays under the answer field until the player answers it, sends another answer, or the round ends.

## Alternatives considered

| Option | Why not |
|---|---|
| The suggestion in the acknowledgement of `answer:submit` | The acknowledgement would wait up to a second for the validator. Two answers sent quickly could then be acknowledged out of order, and the phone would show the wrong one as sent. |
| Suggest at the round's results | No time left to act on it. The vote would have to handle a "did you mean" too. |
| Suggest while typing (as-you-type completion) | Hands out list words before the player commits to anything: an answer generator. |
| Accept two-edit matches automatically, as a wider typo rule | Two edits from short words reach other real words (כלב, כבל): silent wrong matches. A suggestion leaves the choice to the player. |
| Track suggestions per player in Redis | Exact across reconnects, but a write per answer for a soft limit. Per connection, a reconnect resets the count; three lookups and one offer still bound the fishing. |
| A circuit breaker in the game for a failing validator | The 1 s timeout, one lookup at a time per connection and 16 per pod already bound what a slow validator costs. Revisit if `failed` lookups show up as load. |

## Consequences

- Acknowledgements don't wait for suggestions: `game_answer_ack_seconds` still measures only the store.
- A suggestion can reveal one list word per round to a player who was two edits from it. That's the price of the feature, and the limits keep it there.
- Validator load: at most three suggestion lookups per player per round, each about the cost of one validation plus one candidate scan, and never more than four at once per replica.
- The candidate scan reads at most `VALIDATOR_FUZZY_CANDIDATES` entries (500) of the same first letter within two letters of the answer's length. A list that grows past that in one window can miss the closest word, which is a missing offer, not a wrong one. Check it when lists grow.
- Old and new versions mix during a rollout: a new game with an old validator gets 404s, so no offers until the validator is updated. An old game ignores the endpoint; an old web UI ignores the event.
- A new server-to-client event, `answer:suggest`, in the protocol of ADR 0020.
