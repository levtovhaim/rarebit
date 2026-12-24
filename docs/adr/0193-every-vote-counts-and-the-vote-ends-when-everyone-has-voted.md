# 0193. Every vote counts, and the vote ends when everyone has voted

- **Status:** accepted; supersedes ADR 0144 (quick-play votes count once per address)
- **Date:** 2026-12-24
- **Deciders:** platform owner

## Context

- **An unknown answer goes to a room vote** (`apps/game/README.md` → The game): more yes than no accepts it; a tie or no votes rejects it.
- **ADR 0144 counted quick play's votes once per client address,** and not at all from the address of the answer's author, so that a second tab couldn't decide the vote on its owner's answer.
- **People in one room share one address.** Friends around a table, on one Wi-Fi, are the best case of this game, and quick play is its first button. There the rule left out every vote that mattered: with everyone on the author's network, no vote counted, and the answer was rejected though the whole table had accepted it. The game acknowledged each vote and never said it wasn't counted, so it looked broken.
- **Played on the live game on 2026-12-24,** three players on one network. In quick play, everyone voted yes and the answer was rejected; in a private room, the same votes accepted it.
- **The vote lasted 5 seconds.** That's to read the word, ask its author what it is, agree and tap, on each open answer. A vote sent 5.5 seconds after the vote opened was refused, and the answer rejected with no votes.
- **The results said only accepted or rejected.** Players couldn't see that a tie or missing votes had decided it.

## Decision

**Every vote counts, in every room, a player's once. The vote lasts up to 15 seconds and ends as soon as everyone connected has voted. The results show the count.**

- **No address in the vote.** The rule goes, with everything that served it: the hash of each seat's address in Redis (`rb:room:<code>:ip`), `game_votes_discounted_total`, and the privacy notice's line. A vote's field is `<owner>:<voter>` again. The per-address limits on connections, seats and rooms (ADR 0130) stay as they are.
- **`VOTE_SECONDS` is 15 by default,** and it's the most a vote takes. After every vote, and when a voter's connection drops or they leave, the game checks whether anyone is left to wait for, and if not it moves the vote's deadline to now, as a leave already did (ADR 0131). The sweeper then finishes the vote as at any deadline.
- **Whom it waits for:** every person who is connected and still in the room, for each open answer that isn't their own. A player out of the game votes too, so it waits for them. It doesn't wait for bots, who never vote (ADR 0127), or for a player who left or whose connection dropped.
- **An answer nobody has voted on yet keeps its time** while someone who could vote on it is only disconnected. When every voter's connection drops at once (a rollout moves all of them), ending the vote would reject the answer with no votes, in the second or two they need to come back.
- **Across pods:** the check reads the votes after its own vote is written, so when the last two votes land at once on two pods, the later one sees both. The deadline moves in the room's compare-and-set, and only while the room is still in that round's vote, so a late check never ends the next round's. If the check fails, the vote stands and only lasts its time.
- **The results carry the count:** `votes: { yes, no }` on an answer the room voted on, in `round:results` and in the snapshot's last results. The web UI shows it beside the verdict, and says so when nobody voted. The vote's screen says that a tie rejects. The field is optional, so older clients and pods work without it; it isn't in the answers stream, whose fields are ingest's contract (ADR 0169).
- **What accepts doesn't change:** more yes than no.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the rule, and tell the player that their vote didn't count | Honest, and still a game friends can't play in one room |
| Keep one vote per address, but count the author's address too | A table of five gets one vote, the last one cast. Two people who disagree there overwrite each other |
| Apply the rule only when a room has players from several addresses | Two friends and a stranger in quick play is the same case again, and the rule gets harder to explain |
| Send friends to private rooms, where every vote counted | Nothing on the screen said so, and quick play with people beside you is a fair way to play |
| 15 seconds without the early end | Every round with an unknown answer gets 10 seconds longer, for a vote that is usually over in 3 or 4 |
| No time limit: wait for every vote | One phone put down on the table stops the game for everyone |
| End the vote once the outcome is certain (a majority reached) | Someone about to vote loses their turn, and the count shown is of part of the room |

## Consequences

- **Good:**
  - people in one room can play quick play, and an answer they accept is accepted;
  - most votes end in a few seconds, and there's time to talk about a word;
  - a surprising result explains itself: a tie, or nobody voted;
  - the game keeps nothing about a player's address with the room, not even a hash.
- **Bad / risks:**
  - **a person with two tabs can again vote on their own answer in quick play.** What it wins is points in one game: there are no accounts, rankings or prizes, and the room is gone within minutes. ADR 0130's limits cap the seats an address can take. Anything lasting that is built on accepted answers must not trust one room's vote: it needs a guard of its own;
  - one connected player who doesn't vote holds the room for up to 15 seconds, where it was 5;
  - each vote costs two more reads of Redis, and one write when it ends the vote.
- **During a rollout,** a pod without this decision still adds an address hash to the votes it takes in quick play (`<owner>:<voter>:<hash>`) and applies its own rule to them. The new pods count those votes too, and a player who votes on an old pod and changes it on a new one, or the other way round, counts once. The old pods' address keys expire with their rooms. All of it ends with the last old pod.

## How we'll know it was right

The unit tests cover each rule (`apps/game/test/vote.test.ts`): who counts, who is waited for, a check that comes late or fails. The Redis tests play quick play on two pods with five players behind one address: every vote counts, and two last votes at once end the vote. In the browser tests, one player accepts the other's word and both see the count. In the game: `game_answers_total{result="accepted"}` against `rejected`. If nearly every unknown answer is rejected, players still can't vote in time or don't see how; if quick play fills with accepted nonsense, the risk above is real, and the vote needs a guard that doesn't read addresses.
