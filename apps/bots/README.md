# bots

Simulated players for the game: the synthetic game (black-box monitoring), the canary that runs it in the cluster, load tests, and the chaos observer. Node.js 26 + TypeScript + `socket.io-client`. Each bot is a real client of the game's protocol ([ADR 0020](../../docs/adr/0020-game-client-protocol.md)): it reconnects with jitter, resumes with its token, runs the deadline watchdog and moves on when a server drains. So a bots run tests what a phone would see.

Decision: [ADR 0023](../../docs/adr/0023-bots-protocol-clients-judged-by-failed-games.md). Operating it: [runbook](../../docs/runbooks/bots.md).

## Modes

```bash
node dist/main.js synthetic --url https://game.example --origin https://rarebit.example
node dist/main.js load      --url http://game:8080 --rooms 50 --players 6 --games 3
node dist/main.js observe   --url http://game:8080 --rooms 10 --duration 600
node dist/main.js canary    --url http://game:8080 --origin https://rarebit.example --interval 60 --port 8080
```

| Mode | What it does | Passes when |
|---|---|---|
| `synthetic` | one game | it finished correctly |
| `load` | `--rooms` games at once, `--games` each, one after another; rooms start `--ramp` ms apart | at most `--max-failed` games failed, and at least one finished |
| `observe` | the chaos observer: games in `--rooms` rooms back to back for `--duration` seconds, or until SIGTERM; each game's result is printed as it ends | the same as `load` |
| `canary` | one game after another, `--interval` seconds apart, until SIGTERM; serves its verdicts on `--port` (below) | never exits on a verdict: its metrics carry it |

Load, observe and canary always use private rooms, so their games never mix with each other's or with real players'. Synthetic uses a private room too, unless `--game-mode quickplay` (for tests: in a shared environment it would join real players).

Exit codes: **0** passed, **1** failed, **2** bad options or unreadable word lists. SIGTERM or SIGINT stops starting games and lets running ones finish (a synthetic run aborts at once, and fails); a second signal aborts the running games. A canary exits 0 on SIGTERM, its game in progress cut short and not counted, and 1 when it can't serve its port.

## Options

Every option has an environment variable, for Jobs; the command line wins.

| Option | Variable | Default | |
|---|---|---|---|
| `--url` | `BOTS_URL` | required | the game's base URL; several, comma-separated, and bots spread over them and move to the next on a reconnect (behind a load balancer, give one) |
| `--origin` | `BOTS_ORIGIN` | none | the Origin header; the game checks it against its `ALLOWED_ORIGINS` |
| `--socket-path` | `BOTS_SOCKET_PATH` | `/socket.io` | the game's `SOCKET_PATH` |
| `--words` | `BOTS_WORDS_DIR` | `data/categories` in the repo | the word lists the scripted bots answer from |
| `--players` | `BOTS_PLAYERS` | `3` | bots per game, 2–8 |
| `--rooms` | `BOTS_ROOMS` | `1` | games at once, 1–1000 |
| `--games` | `BOTS_GAMES` | `1` | load: games per room |
| `--duration` | `BOTS_DURATION` | `300` | observe: seconds |
| `--interval` | `BOTS_INTERVAL` | `60` | canary: seconds between one game's end and the next one's start, 5–3600 |
| `--port` | `BOTS_PORT` | `8080` | canary: the port of `/healthz`, `/readyz`, `/metrics` and `/version` |
| `--game-mode` | `BOTS_GAME_MODE` | `private` | `quickplay` only for synthetic |
| `--timeout` | `BOTS_TIMEOUT` | `900` | seconds a game may take (a 10-round game with the server's defaults takes about 5 minutes) |
| `--stall-grace` | `BOTS_STALL_GRACE` | `30` | seconds a phase may sit past its deadline: longer than a lease (15 s) plus a sweep |
| `--ramp` | `BOTS_RAMP` | `100` | ms between starting rooms |
| `--max-failed` | `BOTS_MAX_FAILED` | `0` | failed games a load or observe run tolerates |
| `--strategy` | `BOTS_STRATEGY` | `scripted` | how the bots play (below) |
| `--seed` | `BOTS_SEED` | random | an integer: the same seed plays the same answers and votes |
| `--ack-timeout` | `BOTS_ACK_TIMEOUT` | `5000` | ms to wait for a reply |
| `--reconnect-give-up` | `BOTS_RECONNECT_GIVE_UP` | `30` | seconds a bot keeps reconnecting before its game fails |
| `--log-level` | `BOTS_LOG_LEVEL` | `info` | |
| `--quiet` | `BOTS_QUIET` | `false` | only warnings, errors and the final verdict (the `summary` line) are logged; overrides `--log-level`. The variable is `true` or `false` |

`GIT_SHA` goes into every log line as `version`.

## What counts as a failed game

A game fails when:
- it doesn't end within `--timeout`, or a phase sits more than `--stall-grace` past its deadline (the sweeper stopped);
- a bot can't reconnect within `--reconnect-give-up`, or its resume is refused (its seat is gone);
- the game ended for some bots, but another hasn't seen the end `--reconnect-give-up` + 5 s later: it lost its room without noticing;
- the server answers with an error a well-behaved client never gets (`unavailable`, `busy`, `rate_limited`, `not_in_room`, a timeout after a resend...). `too_late`, `not_accepting` and `not_playing` for answers, and `too_late`, `not_voting`, `not_allowed` and `not_found` for votes, are normal;
- the bots disagree on the winners, or a player's final score or strikes aren't the sum of their round results. When every bot missed some round's results (all of them reconnecting at once), the score check is `skipped`, not failed.

## Output

JSON lines on stdout. Every finished game is a `game` line (with `--quiet`, only a failed one):

```json
{"level":"info","msg":"game","ok":true,"aborted":false,"mode":"private","room":"K7Q2MX","players":3,"rounds":10,
 "duration_ms":301234,"winners":["..."],"failure":null,"checks":{"ended":true,"winners_agree":true,"scores":"ok"},
 "reconnects":0,"reconnects_by_bot":[0,0,0],"resumes":0,"unexpected_errors":[]}
```

The run ends with a `summary` line: games, `ok`, `failed`, `aborted`, `passed`, the first 20 failures, game durations, reconnects and resumes, players by how many times each reconnected in its game (`players_by_reconnects`: `{"0": 280, "1": 20}`, the measure of a rolling restart), acknowledgement latency per event (`latency_ms`: n, p50, p95, p99, max) and counters (`counts`: error codes per event, resends, watchdog syncs, draining notices).

## Canary

`deploy/apps/canary` runs this image's `canary` mode on the server, in prod and on kind (never in a preview), as a service of the shared chart, against the game's Service (`http://game:8080`): [ADR 0140](../../docs/adr/0140-a-synthetic-canary-in-the-cluster.md), [runbook](../../docs/runbooks/canary.md).

- **Its games are marked.** Its bots send `{ synthetic: true }` in the Socket.IO handshake, and the game keeps their rooms out of the players' figures and the answers stream ([game README](../game/README.md) → Protocol). The other modes don't mark theirs: their games are meant to load the real path.
- **One game at a time**, each with its own `Stats`, so a canary that runs for days holds one game's samples at most. A game that throws counts as failed: a canary that stopped counting would look healthy.
- **Every game ends.** The whole game, connecting and seating included, fails after `--timeout` (`BOTS_TIMEOUT`, 480 s for the canary), and SIGTERM ends it at once. A connection the server opens but never lets in fails after 10 s, one it closes first fails at once, and an event a bot can't take fails its game, never the process. These hold in every mode.
- **Its endpoints:** `/healthz` (200 while the process serves), `/readyz` (503 once it's stopping), `/version` (`GIT_SHA`) and `/metrics`:

| Metric | Type | |
|---|---|---|
| `canary_games_total{result}` | counter | games played to a verdict: `ok` or `failed` |
| `canary_consecutive_failures` | gauge | failed games in a row since the last that passed |
| `canary_last_success_timestamp_seconds` | gauge | when the last passed game ended; its start before its first |
| `canary_last_game_timestamp_seconds` | gauge | when the last game ended, whatever its verdict; its start before its first |
| `canary_game_duration_seconds` | histogram | passed games, from connecting to the last bot seeing the end |
| `canary_round_duration_seconds` | histogram | passed games' duration over their rounds |

The alerts on them are `deploy/platform/alerts/canary.yaml`.

## Strategies: the persona hook

How a bot plays is a `Strategy` ([`src/strategy.ts`](src/strategy.ts)): a nickname, an answer for a round (`{ text, afterMs }` or none) and a vote on another player's answer (accept, reject or abstain). Both may be async, so a persona that asks a model fits. The client and the game flow never pick an answer or a vote themselves.

The built-in `scripted` strategy answers with a listed word 75% of the time, a made-up word with the round's letter 15% (rejected, or voted on), and nothing 10%, between 20% and 70% of the way through the round; it accepts half the votes. A new persona is a new `Strategy`, registered by name in `strategy.ts`.

## Running against an environment

- **One URL** behind the load balancer; the bots don't need to know the pods.
- **`--origin`** must be in the game's `ALLOWED_ORIGINS`.
- **Load tests come from a few addresses:** the game accepts `MAX_CONNECTIONS_PER_IP` connections per address per pod (default 20), and per address across its pods `RATE_LIMIT_CONNECTIONS` connection attempts, `RATE_LIMIT_JOINS` seats and `RATE_LIMIT_ROOMS` rooms a minute (defaults 120, 30 and 10, ADR 0130). Raise them on the target, or bots fail to connect with `too_many_connections` or `too_many_attempts`, or to join with `too_many_joins` or `too_many_rooms`. The local stack, kind and previews raise the per-address ones already.
- **Rooms are real rooms:** they live in the game's Redis until their TTL (10 minutes after a game ends).

## Image

[`Dockerfile`](Dockerfile) ([ADR 0025](../../docs/adr/0025-bots-image-and-smoke-from-it.md)), built like the game's (ADR 0022): `node:26.15.0-trixie-slim` to build, `gcr.io/distroless/nodejs26-debian13:nonroot` to run, both pinned by digest. The word lists are in `/data/categories` (`BOTS_WORDS_DIR`).

- `ENTRYPOINT ["/nodejs/bin/node", "/app/dist/main.js"]`, `CMD ["synthetic"]`: the image alone runs the synthetic game; a Job's `args:` give another mode and its options, e.g. `args: ["observe", "--rooms", "10", "--duration", "600"]`.
- Settings come from `BOTS_*` variables (Options, above), so a CronJob needs only `BOTS_URL` and `BOTS_ORIGIN`.
- User `65532:65532`, a read-only root filesystem, no shell; Node is PID 1, so SIGTERM stops new games and the summary is still printed.
- About 180 MB unpacked, almost all of it the Node binary.

`make bots-image-smoke` checks it without a game server: the user, size and file modes, production dependencies only, the word lists, no shell, the Node release `.mise.toml` pins in the image and its build stage; no options → exit 2 with the version in the log; a game against nowhere → exit 1 (the lists loaded); no lists → exit 2; SIGTERM → one node process that prints its summary and exits within seconds. A real game against the image is `make smoke`.

## Build and test

```bash
make bots              # npm ci (scripts disabled), tsc type check, unit tests, build to dist/
make bots-integration  # the bots against two real game servers (apps/game/dist), a throwaway Redis and a fake validator
make bots-image        # the image, tagged rarebit-bots:dev
make bots-image-smoke  # the image's contract (above)
```

`make bots-integration` needs `make game` and `make bots` first. Its fake validator judges answers by the word lists: a listed word is valid, an unlisted one with the round's letter is unknown (so the room votes), anything else invalid.

The unit tests cover the options, the scripted strategy (answer mix, timing, votes, the same seed giving the same run), the word lists and the percentiles. The integration tests:
- a private game with a vote, the scores checked;
- a quick-play game: the bots meet in one public room;
- four games at once, each room's bots spread over both servers;
- a server SIGKILLed mid-round: every game finishes, the bots resume on the other server;
- a server drained (SIGTERM) mid-round: every game finishes, and the server exits 0;
- both servers gone: the game fails with the reason, in bounded time;
- the command itself: `synthetic` exits 0 with its summary line, bad options exit 2.
