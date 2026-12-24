# fake-game

A stand-in for the game server, for the browser tests on hosts that can't run the real stack. The Windows and macOS CI runners can't run Linux containers, so they have no Redis, Postgres or validator; this is one Node.js process that serves the built web UI and the game's Socket.IO protocol on one port, from memory, with the word lists in [`data/categories`](../../data/categories). Plain ESM JavaScript and one dependency (`socket.io`, the same major as `apps/game`), so a runner needs only Node.

```bash
npm ci --prefix tests/fake-game
node tests/fake-game/server.mjs --port 8081 --web apps/web/dist     # after make web
```

It prints one JSON line, `{"msg":"listening","url":"http://127.0.0.1:8081",...}`, and serves:
- the game's protocol ([apps/game/README.md → Protocol](../../apps/game/README.md#protocol)) at `--socket-path`;
- the UI the way [`apps/web/nginx.conf`](../../apps/web/nginx.conf) does: the page at any path that ends in `/` (so `/pr-12/` works), the hashed files under `assets/` at any prefix (a missing one a 404 with `Cache-Control: no-store`), `recover.js` at any prefix (ADR 0147), a prefix without its slash redirected to it, 404 for anything else, and the same security headers (a test compares them with `nginx.conf`, so a page that breaks the Content-Security-Policy breaks here too);
- `/healthz`, `/readyz` (200 until it stops) and `/version` (`{"version":"fake"}`).

SIGTERM or SIGINT closes every connection and exits 0; a second signal exits 1 at once.

**The browser tests against it:** `make e2e-fake` runs [`run-e2e.sh`](run-e2e.sh), which builds the web UI, starts the fake with short games, plays [`tests/e2e`](../e2e) with `E2E_TARGET=fake` and stops it. CI runs the same script in the `e2e-fake` check: on Linux and Windows for every pull request that touches the tests, the fake, the web UI or the word lists. The `macos` workflow runs it on macOS, twice a week ([ADR 0120](../../docs/adr/0120-browser-tests-on-windows-and-macos-play-a-fake-game.md), [ADR 0191](../../docs/adr/0191-macos-tests-in-their-own-workflow-twice-a-week.md), [runbook](../../docs/runbooks/e2e.md)).

## Options

| Option | Default | |
|---|---|---|
| `--port` | `8081` | `0` picks a free port |
| `--host` | `127.0.0.1` | |
| `--web` | none | the built UI (`apps/web/dist`); without it, only the game and the endpoints |
| `--words` | `data/categories` in this repo | |
| `--socket-path` | `/socket.io` | the game's `SOCKET_PATH` |
| `--allowed-origins` | `*` | comma-separated, as the game's `ALLOWED_ORIGINS` |
| `--round-seconds` | `20` | 3–120, as the game's `ROUND_SECONDS` |
| `--vote-seconds` | `15` | 2–60, at most: the vote ends once everyone has voted (ADR 0193) |
| `--results-seconds` | `5` | 1–60 |
| `--rounds` | `10` | 1–30, the game's `MAX_ROUNDS` |
| `--max-strikes` | `3` | 1–10 |
| `--seed` | `1` | the rounds' categories and letters. Every room plays the same sequence, whatever order rooms are made in, so a test knows round 1's category and letter for a given seed |
| `--quickplay-min-players` | `3` | 2–8 |
| `--quickplay-countdown-seconds` | `15` | 0–120 |

## What it covers

Everything a private game of 2–8 players and a quick-play game go through, with the real server's payloads, acknowledgements, error codes and phase order: create, join, start (host only), rounds with server deadlines and `serverNow`, answers (resent until the deadline, the last one counts; `too_late` after it), "did you mean …?" (`answer:suggest`), the vote on unknown answers (every vote counts, and it ends once everyone has voted, or 5 seconds after only players who dropped are missing, ADR 0193), results with verdicts, points and the vote's count, strikes and elimination, `game:end` with the winners, `room:resume` with a new token (the old one stops working and the seat's older connection is closed), `room:sync`, `room:leave` (the seat given up for good, ADR 0131: its token dropped; during a game the player is out, ranked last and out of the win, their answer out of a running vote, and the host role moves on; from the final ranking they stay in it, disconnected), `room:rematch` (a new game with the same players, ADR 0123), `player:report` (ADR 0134: the game's checks and error codes, logged once per reporter, reported player and room, without the per-address limit; its log line has the room, both ids and both nicknames, not the answer), quick play against bots (below), one seat per connection, the rate limit (10 events, then 5 a second) and the failed-join limit (5). Its clock is the wall time it started at, moved on by a monotonic timer (`steadyNow` in [`lib/game.mjs`](lib/game.mjs)): deadlines and `serverNow` come from it, so a step of the machine's clock mid-game moves neither (the runbook's e2e-fake table has the Windows case). The scoring, the vote and the round choice are `apps/game/src/rules.ts`'s rules in [`lib/rules.mjs`](lib/rules.mjs).

**Bots** (ADR 0127, [`lib/bots.mjs`](lib/bots.mjs), the real game's names and counts): `quickplay:bots` from a public room before round 1 adds bots until the table has 4 players (at least one, never past the free seats: a player alone gets 3), takes the room out of matchmaking and starts round 1 at once; asking again once they're in is `{ ok: true }`. The errors are the game's: `not_in_room`, `not_allowed` (a private room, or no seat free), `already_started`. A bot is `bot: true` in the snapshot (everyone else `false`), always connected, with no resume token. Bots answer as each round starts, a different word of the round's list each, so the fake rules them valid; they never vote, and an unknown answer no person could vote on is rejected without a vote. The game ends once no person is still in it, and a room with only bots left is gone. A rematch from a game with bots brings the same bots (new ids, same names), so its host can start at once.

## What it doesn't

- **The validator's matching.** An answer is valid when its key (niqqud, final letters, spaces and punctuation removed) equals a listed word's key for the round's category, and invalid when it has no letters, starts with another letter, or equals a listed word's key in a category this one refuses (a plant as a food, with `reason: "refused"` on its results line, ADR 0194); everything else is unknown and goes to the vote. The validator also accepts spelling variants (שולחן = שלחן) and one-edit typos from four letters on, so some answers it accepts are voted on here.
- **The offensive-word filter:** no nickname is refused as `nickname_blocked`, and no answer is `blocked`.
- **Bots that miss a round:** the real game's bots now and then answer nothing (a strike), and take their words from the validator (`POST /v1/words`); the fake's always answer, from the word lists here.
- **Several pods, Redis and failures:** one process holds every room; there's no `server:draining`, no `busy` or `unavailable`, no per-address connection limit, no waiting for categories, no rarity bonus (the real game's is 0 until its rarity table exists), no `/metrics` and no answer stream.

Tests that need any of these run against the real stack only (`@stack` in `tests/e2e`).

## Tests

`npm test` (Node's own test runner, no other dependency): the word matching and suggestions, the rules, a whole game on a manual clock (the vote, elimination, resume, leave, quick play, the seed), the default clock across a step of the machine's clock mid-round, bots (how many come, their answers, no vote, the end, a rematch), and the server over a real WebSocket (a minimal Socket.IO client in [`test/helpers.mjs`](test/helpers.mjs)): payload checks, the rate limit, one seat per connection, the failed-join limit, the static files and their headers, and `server.mjs` stopping cleanly on SIGTERM (Linux and macOS; Windows has no SIGTERM to send).

The bots play it like the real server: `node apps/bots/dist/main.js synthetic --url http://127.0.0.1:8081 --origin http://127.0.0.1:8081` (after `make bots`).
