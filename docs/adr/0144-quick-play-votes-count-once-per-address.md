# 0144. Quick-play votes count once per address

- **Status:** accepted; adds to ADR 0019 (one more key per room in the game's Redis) and to ADR 0130 (the client address its limits read is the one the vote compares)
- **Date:** 2026-12-09
- **Deciders:** platform owner

## Context

- **An unknown answer goes to a room vote** (`VOTE_SECONDS`): a majority of the votes cast accepts it, and a tie or no votes rejects it (`voteAccepted` in `apps/game/src/rules.ts`). The answer's author doesn't vote on it.
- **The vote checked only who the voter is:** a seated player, still in the room, who isn't the author (the `VOTE` script in `apps/game/src/store.ts`). In quick play anyone takes a seat in the open public room, so one person can open a second tab or device and hold two or three seats in the same room: the per-address limits allow that (20 connections per pod, 30 seats a minute, ADR 0130). Those seats then decide the vote on the person's own answer, or outvote everyone else on a rival's.
- **Private rooms are another case.** Their players join with a code one of them shared: they invited each other, and they often play on one Wi-Fi, so several players on one address is normal there.
- **The game already knows each connection's address:** the `X-Forwarded-For` entry `TRUSTED_PROXY_HOPS` from the end, as an IPv4 address or an IPv6 /64 (ADR 0130), kept on the socket for the per-address limits.

## Decision

**In a public room, the vote counts one vote per client address, the last one cast from it, and none from the address of the answer's author. Private rooms count every vote, as before.**

- **What a room keeps:** for each quick-play seat, a hash of its address: the first 128 bits of SHA-256 of a random salt, one per room, and the address as the limits count it. Never the address itself. It's written when the seat is taken (`quickplay:join`) and again on every `room:resume`, so a seat's address is its latest connection's. It lives in `rb:room:<code>:ip` (player id → hash, and the salt), which the room's compare-and-set keeps alive as it keeps the token hashes, and which goes when the room is deleted or expires. A private room has no such key.
- **The rule is in the `VOTE` script**, in the same step as the write (ADR 0021), so two pods taking votes at once can't both count one address. A vote from the hash of the answer's author is taken but not counted. A vote from a hash that already voted on the answer replaces that vote. A player's own later vote replaces their earlier one, as before. Each vote's field keeps the voter's hash as it was when the vote was cast (`<owner>:<voter>:<hash>`), so a later change of address doesn't move an earlier vote.
- **No address, no grouping:** a connection whose address couldn't be read (`invalid`), and a seat whose hash couldn't be written (best effort: the join goes on, and `game_redis_errors_total` counts it), vote as in a private room, each counted on its own.
- **The protocol doesn't change:** `vote:cast` is acknowledged as before, whether or not the vote counts, so the client isn't told. The web UI and the fake game (ADR 0120) are unchanged.
- **Counted:** `game_votes_discounted_total{reason}`: `author_address` for a vote not counted, `shared_address` for a vote replaced by a later one from its address. No label carries a room, a player or an address.
- **The privacy notice** (`apps/web/src/locales/he.ts`) says what the room keeps and why.

## Alternatives considered

| Option | Why not |
|---|---|
| In quick play, an unknown answer scores 0, with no vote | Nothing left to sway, but a real, rare answer the word lists don't have yet (the kind the game's scoring rewards) would always lose in quick play. It changes the game rather than closing the gap. The next step if address grouping proves too weak |
| Keep the addresses, not hashes | The same rule, with every quick-play player's address held in Redis for up to two hours |
| A hash keyed with one secret for all rooms, instead of a salt kept with each room | Harder to reverse for someone who can read Redis, but one more Secret to provision in every environment; the per-room salt already makes a hash useless outside its room |
| Never seat two connections from one address in the same public room | Friends on one Wi-Fi couldn't play quick play together, and a second seat on another network would still vote |
| Group voters by an id the browser keeps | The client controls it: a private window gets a new one |
| Weigh voters by history or reputation | The game has no accounts and keeps no history to weigh |

## Consequences

- **Good:**
  - a second tab, window or device on the same network no longer decides the vote on its owner's answer, nor outvotes the room: it counts once, and not at all on its owner's answer;
  - the rule holds across pods and reconnects, since it's applied in Redis, in one step with the write;
  - the room keeps no address, and a hash means nothing outside its room.
- **Bad / risks:**
  - it raises the bar, and doesn't prove who anyone is: a seat on a second network (a phone on mobile data beside home Wi-Fi, a VPN) still gets a counted vote;
  - strangers behind one address (a carrier's NAT, an office, a campus) who land in the same quick-play room count as one voter, and one on the author's address can't sway their answer. That costs them a vote, never an answer, and a room has 8 seats at most;
  - the salt sits next to the hashes, so someone who can read Redis could recover an IPv4 address by trying all 2^32 of them. Redis is reachable only inside the cluster, keeps nothing on disk (`deploy/apps/redis`), and the key goes with the room;
  - an answer whose only voters share its author's address gets no counted vote and is rejected, as one nobody voted on is;
  - two more small Redis calls on each quick-play join and resume, and a read of the round's vote fields (a few dozen at most) on each vote.
- **During a rollout,** a pod without the rule counts votes as before, and a room it extends doesn't extend the address key, which then expires with the room's earlier deadline: votes in that room count as before. Both end once every pod runs the rule.

## How we'll know it was right

Unit tests (the engine on the in-memory store) cover each case: a vote from the author's address isn't counted, two seats on one address count once (the last vote), a voter can still change their own vote, a resume from the author's network stops that seat's vote counting, an IPv6 /64 groups as one address and an unreadable address doesn't, and a private room counts every vote. The Redis tests play a quick-play game on two pods behind a proxy with five seats on three addresses: the votes are acknowledged, the answer is rejected (every vote counted would accept it), the room's keys hold no address, the address key expires with the room and goes when the room is removed, and a private room has none. In prod, `game_votes_discounted_total` against the votes on unknown answers: a high share of `shared_address` in ordinary play would mean many honest players behind shared addresses, and a reason to revisit the alternatives.
