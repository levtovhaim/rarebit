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

**Every vote counts, in every room, a player's once. The vote lasts up to 15 seconds and ends as soon as everyone has voted. The results show the count.**

- **No address in the vote.** The rule goes, with everything that served it: the hash of each seat's address in Redis (`rb:room:<code>:ip`), `game_votes_discounted_total`, and the privacy notice's line. A vote's field is `<owner>:<voter>` again. The per-address limits on connections, seats and rooms (ADR 0130) stay as they are.
- **`VOTE_SECONDS` is 15 by default,** and it's the most a vote takes. After every vote, and when a voter's connection drops, comes back, or they leave, the game checks whom the vote still waits for and moves its deadline, as a leave already did (ADR 0131). The sweeper then finishes the vote as at any deadline.

  | Still to vote | The vote ends |
  |---|---|
  | nobody | now |
  | only people whose connection dropped | 5 seconds from then, or at its time if that's sooner |
  | someone who is connected | when its time is up |

- **Whom it waits for:** every person still in the room, for each open answer that isn't their own. A player out of the game votes too, so it waits for them. It doesn't wait for bots, who never vote (ADR 0127), or for a player who left.
- **Someone whose connection dropped gets 5 seconds, not the whole vote and not none.** A page reloaded, or moved to another pod by a rollout, is back within 2 or 3 seconds, and a rollout drops everyone on a pod together: ending the vote at once would decide an answer on the one vote cast before it. A closed tab never comes back, and its seat stays in the room without a connection: waiting its whole time would add 15 seconds to every vote of that game.
- **Back in time, the vote has its whole time again:** the room keeps when the vote's time is up (`voteEnds`), and the deadline moves back there while someone connected still hasn't voted. A vote never lasts longer than `VOTE_SECONDS`.
- **Across pods:** the check reads the votes after its own vote is written, so when the last two votes land at once on two pods, the later one sees both. The deadline moves in the room's compare-and-set, and only while the room is still in that round's vote, so a late check never ends the next round's. If the check fails, the vote stands and keeps the deadline it had.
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
| A second or two after the last vote, to correct a mistaken tap | Every vote in every game waits for it, for a rare slip. In a game of two, the first tap is the last vote, so it can't be changed |

## Consequences

- **Good:**
  - people in one room can play quick play, and an answer they accept is accepted;
  - most votes end in a few seconds, and there's time to talk about a word;
  - a surprising result explains itself: a tie, or nobody voted;
  - the game keeps nothing about a player's address with the room, not even a hash.
- **Bad / risks:**
  - **a person with several tabs can again decide votes in quick play:** accept their own answer, or vote down everyone else's, and three rejected answers put a player out. ADR 0130's limits don't stop it: they allow one address 30 seats a minute, and a room has 8. What it wins or spoils is one game: there are no accounts, rankings or prizes, and the room is gone within minutes. Anything lasting that is built on accepted answers must not trust one room's vote, nor the rooms of one person: it needs a guard of its own;
  - one connected player who doesn't vote holds the room for up to 15 seconds, where it was 5;
  - a player who closed the tab without leaving costs 5 seconds in every vote they could have voted in;
  - each vote costs two more reads of Redis, and one write when it moves the deadline.
- **During a rollout,** a pod without this decision still adds an address hash to the votes it takes in quick play (`<owner>:<voter>:<hash>`) and applies its own rule to them:
  - the new pods count those votes too, and a player who votes on an old pod and changes it on a new one counts once;
  - a player on the author's address who changes a new pod's vote on an old one loses it, by the old rule;
  - a vote whose last voter is on an old pod runs its time;
  - the old pods' address keys expire by themselves, within two hours, also when their room is gone sooner.

  All of it ends with the last old pod.

## How we'll know it was right

The unit tests cover each rule (`apps/game/test/vote.test.ts`): who counts, who is waited for and how long, everyone's page reloading in the middle of a vote, a check that comes late or fails. The Redis tests play quick play on two pods with five players behind one address: every vote counts, two last votes at once end the vote, and a player who drops can come back and vote. In the browser tests, one player accepts the other's word and both see the count. In the game: `game_answers_total{result="accepted"}` against `rejected`. If nearly every unknown answer is rejected, players still can't vote in time or don't see how; if quick play fills with accepted nonsense, the risk above is real, and the vote needs a guard that doesn't read addresses.
