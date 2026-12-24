# game

The game server: rooms, rounds, validation, the vote and scoring, over Socket.IO (WebSocket only). Rounds are server-authoritative, and **all state is in Redis**, so any pod can serve any room and a round goes on when the pod that started it goes away. Node.js 26 + TypeScript.

Decisions:
- [ADR 0019](../../docs/adr/0019-game-state-in-redis.md): room state and matchmaking in Redis;
- [ADR 0020](../../docs/adr/0020-game-client-protocol.md): the client protocol;
- [ADR 0021](../../docs/adr/0021-game-timers-swept-with-leases.md): the timers, swept by every pod under leases;
- [ADR 0127](../../docs/adr/0127-quick-play-against-bots.md): quick play against bots.

Operating it: [runbook](../../docs/runbooks/game.md).

## The game

- **Private rooms:** 2–8 players, a 6-character code (no 0/O/1/I/L), and a host who starts the game.
- **Quick play:** players join the open public room. It starts after a `QUICKPLAY_COUNTDOWN_SECONDS` countdown once `QUICKPLAY_MIN_PLAYERS` are connected, or at once when 8 have joined. The countdown stops if too few stay connected. The same nickname twice in one public room becomes "דני 2".
- **Quick play against bots** ([ADR 0127](../../docs/adr/0127-quick-play-against-bots.md)): a waiting player can send `quickplay:bots`. Bots fill the room up to 4 players (a solo player gets 3, at least one bot, never more than the free seats), and the game starts at once; the room leaves matchmaking.
  - Bots are players with `bot: true`, playful names (`src/bots.ts`), no connection and no resume token, so no client can take or resume a bot seat.
  - A bot's answer for a round is decided when the round starts: a different random list word from the validator's `POST /v1/words` for each bot, or nothing 15 % of the time (a strike). It's written into the room (`botAnswers`, with its round) in the compare-and-set that starts the round, so whichever pod evaluates the round scores it, after any pod restart. A bot left without a word (the validator gave none in 1.5 s, one try, or fewer than there are bots) sits the round out with no strike, as does every bot while no person in the room is connected (no lookup then).
  - Inside a round bots count like anyone: validated, shared answers 5, in the results and the standings. Their answers never reach the answers stream.
  - Nothing waits on a bot: bots never vote, and with no human but the author able to vote on any unknown answer there's no vote phase (those answers are rejected; one the validator couldn't check costs no strike); the game also ends once no human is still in it; when the last human leaves, the room is deleted; a rematch (ADR 0123) gets the same bots, so its host can start at once.
- **Rounds:** each round picks a category, then a letter with at least 3 entries in that category (from the validator's `GET /v1/categories`), not repeating a pair within a game. Players have `ROUND_SECONDS` to answer.
  - If no pod can get the categories (the validator down and nothing cached), the room waits and retries after 2, 4, 8, then every 10 seconds; its state shows `notice: "waiting_for_categories"`.
- **Validation:** answers that are empty or blocked by the offensive-word filter are invalid; a blocked answer's text is never shown to the other players. The validator checks the others: `valid`, `invalid` or `unknown`.
  - Unknown answers go to a room vote ([ADR 0193](../../docs/adr/0193-every-vote-counts-and-the-vote-ends-when-everyone-has-voted.md)); a majority of the votes cast accepts, and a tie or no votes rejects. The author doesn't vote on their own answer. Every vote counts, in every room, a player's once (the last one cast); a player out of the game votes too.
  - The vote lasts `VOTE_SECONDS` at most: it ends as soon as every person in the room has voted on every answer that isn't their own. It doesn't wait for a player who left. When only players whose connection dropped are missing, it gives them 5 seconds; once one is back, the vote has its whole time again. The results show how many voted for and against.
  - When the validator can't give a verdict within `VALIDATOR_BUDGET_MS`, the answer counts as unknown too: no answer to an attempt within 3.5 s, connection errors and 502/503/504 after their retries, any other error, or a call this pod didn't send (its slots full, or the circuit breaker open). See [Calls to the validator](#calls-to-the-validator).
  - A word of a category the round's one refuses (a raw plant as a food, [ADR 0194](../../docs/adr/0194-a-category-can-refuse-anothers-words.md)) is `invalid` with the reason `refused`: no vote, a strike, and its line in the results says why.
- **The offensive-word filter** ([ADR 0129](../../docs/adr/0129-the-word-filter-matches-normalized-letter-runs.md)) checks nicknames (refused as `nickname_blocked`) and answers (`blocked`). It's a filter, not moderation: it narrows evasion, it doesn't end it.
  - **The list is data:** [`src/filter/blocklist.json`](src/filter/blocklist.json), curated by hand (MIT), 72 terms and 26 allowed words. Each term is `anywhere` (inside any text), `inNickname` (a whole word, or inside any word of a nickname), `word` (a whole word) or `nicknameWord` (a whole word, in nicknames only). Hebrew `inNickname` and `word` terms also match after prefix letters (ה ו ב כ ל מ ש). `allow` lists innocent words that hold a term: a match inside one of them doesn't count. The server validates the file at startup and won't start on a bad one.
  - **What it sees through:** niqqud and cantillation, presentation forms and ligatures, final letters, case, accents and full-width letters, zero-width and bidi characters, dots, dashes, underscores and apostrophes inside a word, spaced-out letters, repeated letters, digit and symbol look-alikes (0→o, 1→i or l, @→a, $→s, ...), Cyrillic and Greek letters drawn like Latin ones, v for u, ph for f, defective spelling (no vav or yod), and Hebrew typed on the Latin keys of a Hebrew keyboard. The last two only for Hebrew terms of 4 letters or more. What it can't read it refuses: a word that mixes Hebrew and Latin letters, an answer with a letter of any other script, and a text that decomposes into more than 256 characters.
  - **To change the list:** edit the JSON, add a case to `test/filter-cases.ts` (a spelling it must block, or an innocent word it must let through), and run `make game`. The tests fail when a word in `data/categories` would be blocked as an answer, a bot name as a nickname, a term isn't blocked on its own, an allowed word holds no term or is prefix letters and then a term, or two entries read the same.
- **Scoring:**
  - valid and unique in the room: 10; valid and shared (same comparison key): 5. A misspelling the validator matches to a list entry (a spelling variant or a one-letter typo) gets that entry's key, so it shares with the correct spelling;
  - plus a rarity bonus of 0–5 (0 until the rarity table exists);
  - anything not valid is a strike, and `MAX_STRIKES` eliminates a player, who keeps their points.
- **End:** after `MAX_ROUNDS`, or when one player is left in the game (in a game with bots, also when no human is left in it, ADR 0127). The last round's results show for `RESULTS_SECONDS` like every round's, and the game ends when that pause does ([ADR 0121](../../docs/adr/0121-the-last-rounds-results-get-their-pause-before-the-end.md)); a game whose players leave during a pause, leaving one, ends there. The highest total wins, eliminated or not. Ties go to fewer strikes, then it's a shared win.

## How scoring works

`scoreRound` and `applyScores` in `src/rules.ts` score a round. One worked example: category animals, letter כ, and four players (a shared answer needs two players, so one more than the three kinds of answer). `MAX_STRIKES` is 3, and the rarity table gives "כרישון" (a rare answer) a bonus of 4.

| Player | Answer | Verdict | Same key as | Points | Strike |
|---|---|---|---|---|---|
| Dana | כלב | valid | Avi | 5 (shared) + 0 | no |
| Avi | כלב | valid | Dana | 5 (shared) + 0 | no |
| Noa | כרישון | valid, unique, with a rarity bonus of 4 | – | 10 + 4 = 14 | no |
| Gil | כסא | invalid (not an animal) | – | 0 | yes |

- Dana and Avi gave the same answer (the validator returns the same comparison key), so each gets 5 instead of 10.
- Noa's answer is valid and nobody else gave it: 10, plus the rarity bonus (0–5, rounded and clamped; 0 until the rarity table exists).
- Gil's answer is invalid: no points and a strike. His third strike would eliminate him, and he'd keep his points.
- An `unknown` answer that the room vote accepts is scored as valid; one that is rejected is a strike.

The round's points are added to each player's total, and the round's strikes to their strikes. Only players still in the game are scored.

## Protocol

Clients connect with `transports: ["websocket"]` to `SOCKET_PATH` (default `/socket.io`). Every client event needs an acknowledgement callback, and gets `{ ok: true, ... }` or `{ ok: false, error: "<code>" }`.

| Client → server | Payload | Reply (besides `ok`) |
|---|---|---|
| `room:create` | `{ nickname }` | `roomCode, playerId, token, state` |
| `room:join` | `{ roomCode, nickname }` | the same |
| `quickplay:join` | `{ nickname }` | the same |
| `quickplay:bots` | `{}` | from a public room before round 1: bots fill its empty seats and the game starts now (ADR 0127). Asking again once the bots are in does nothing |
| `room:resume` | `{ roomCode, playerId, token }` | `token, state, myAnswer`: after a reconnect, on any pod. The token is new; the old one stops working. `myAnswer` is `{ round, answer }`, the answer this player locked in while the round runs, else `null` (ADR 0122) |
| `game:start` | `{}` | host only, private rooms, 2+ players |
| `answer:submit` | `{ round, answer }` | `answer`: the answer as stored (trimmed, spaces collapsed, at most 64 characters), what the player sees locked in (ADR 0122). Can be resent until the deadline; the last one counts. A "did you mean …?" offer may follow as `answer:suggest`, for the stored answer |
| `vote:cast` | `{ round, playerId, accept }` | `playerId` is the answer's author. Can be sent again to change the vote until the vote ends; the last one counts. `not_found` once that answer left the vote (its author left, ADR 0131) |
| `room:leave` | `{}` | the seat is given up for good, its token dropped (ADR 0131). Before the game the player is gone; during it they're out (`left`), keeping their points but ranked last and out of the win, with no strikes and nothing waiting on them (their answer leaves a running vote); from the final ranking they stay in it as they finished, only disconnected, and the seat can't be resumed or move to a rematch. A leave that lands while a sweep scores the round counts as if it came first. When no person is left in the room (a game with bots), it ends at once. Asking again does nothing |
| `room:sync` | `{}` | `state, myAnswer`, for a client that suspects it missed an event (`myAnswer` as in `room:resume`) |
| `room:rematch` | `{}` | `roomCode, playerId, token, state`: from an ended room, a seat in a new private room with the same players (ADR 0123). The first to ask opens it and hosts it, the next ones join it; asking again gives the same seat with a new token |
| `player:report` | `{ playerId }` | `{}`: a report of another person in the room, written to the log as one `"msg":"player reported"` line and counted; nothing is stored and the room doesn't change (ADR 0134). The reporter must still hold the seat (`not_in_room`); the reported player must be someone else in the room, who may have left it since, and not a bot (`not_allowed`). The same reporter reporting the same player again in the room is acknowledged without a second line or count: Redis keeps each pair with the room, so a reconnect or another pod doesn't log it twice. Mute has no event: it stays in the browser |

| Server → client | Payload |
|---|---|
| `room:state` | the room snapshot, after every change: players (each with `bot`: true for a bot, ADR 0127), scores, phase, `deadline`, `serverNow`, `notice`, the last results; in an ended room, `rematch: { players }`, who moved to the new game (ADR 0123) |
| `round:start` | `{ round, letter, category: { id, name }, deadline, serverNow }` |
| `vote:start` | `{ round, items: [{ playerId, nickname, answer }], deadline, serverNow }` |
| `round:results` | `{ round, letter, category, answers: [{ playerId, nickname, answer, verdict, final, points, strike, votes? }], standings, serverNow }`; `votes` is `{ yes, no }` on an answer the room voted on, and absent on every other (ADR 0193); each standing is `{ id, nickname, score, strikes, eliminated, left }`, those who left after everyone who stayed (ADR 0131) |
| `answer:suggest` | `{ round, answer, suggestion }`, to the player who sent `answer` only: the list word closest to an answer that matched nothing ("did you mean …?", ADR 0050). At most one a round; a client shows it only while `answer` is still its latest answer in that round |
| `game:end` | `{ winners: [playerId], standings }`, when the last round's results pause ends: the phase is then `ended`. A player who left during the game is never a winner (ADR 0131) |
| `server:draining` | `{}`: reconnect (to another pod) and send `room:resume`. A draining pod sends it at once to a connection that holds no seat (after the reply to any request it is still serving), and to the others when the drain delay ends (ADR 0149) |

**A refused word's line** (ADR 0194), in `round:results` and in the snapshot's last results, also has `reason: "refused"`. Every other line has no `reason`, whatever its verdict; neither does any line from a game or a validator from before it. A client that doesn't know the field shows the verdict alone.

**The synthetic canary's connections** (ADR 0140) say so in the handshake: `io(url, { auth: { synthetic: true } })`. A room such a connection creates is marked synthetic, and so is its rematch. Its rounds count only in `game_synthetic_rounds_total` and its rooms in `game_synthetic_rooms_total`: its answers stay out of the answers stream (and so out of rarity), out of `game_answers_total`, `game_rounds_total` and `game_rooms_created_total`, and out of the active-rooms gauge. Such a connection's answers stay out of `game_answer_ack_seconds` (the players' SLO) and get no "did you mean …?", and its `quickplay:join` is refused with `not_allowed`, so it never sits in a player's game. Everything else is the same: the limits, the filter, the rules. Any client may send the mark; it only takes its own games out of the figures.

Deadlines are epoch milliseconds on the server's clock (Redis's). A client shows `deadline - serverNow` from the moment the event arrived, so a skewed phone clock doesn't matter.

What a client must do:
- **Watchdog:** if a deadline has passed by 1.5 s and no new `room:state` came, send `room:sync`.
- **Reconnect jitter:** after `server:draining` or a dropped connection, wait a random 0–2 s before reconnecting.
- **Keep the newest token:** every `room:resume` returns a new one.
- **One seat per connection:** joining or creating another room leaves the room the connection was in. Opening the same seat in a second tab closes the first. A rematch moves the connection to the new room too, but keeps the seat in the ended room, marked as moved.

Limits:
- a frame is at most 16 KiB; a nickname at most 64 characters as sent (2–16 after cleaning), an answer 256 as sent (64 kept);
- 10 events in a burst, then 5 a second, per connection;
- after 5 joins or resumes refused with `not_found` or `bad_token`, the server closes the connection;
- each pod accepts `MAX_CONNECTIONS_PER_IP` connections per client address; more fail to connect with `too_many_connections`;
- per client address across all pods, counted in Redis in fixed windows of `RATE_LIMIT_WINDOW_SECONDS` (ADR 0130):
  - `RATE_LIMIT_CONNECTIONS` connection attempts; more fail to connect with `too_many_attempts`. A refused connection is closed once the refusal is sent, and a connection gets one handshake: a second on the same WebSocket is refused (`too_many_attempts`) and closed;
  - `RATE_LIMIT_JOINS` seats taken (`room:create`, `room:join`, `quickplay:join`, `room:rematch`); more are refused with `too_many_joins`;
  - `RATE_LIMIT_ROOMS` rooms opened (`room:create`, and `quickplay:bots`, which takes its room out of matchmaking); more are refused with `too_many_rooms`;
  - `RATE_LIMIT_REPORTS` `player:report` tries, refused and repeated ones included; more are refused with `too_many_reports` (ADR 0134);
  - a refused request's reply carries `retryAfterSeconds`, the time left in its window. `room:resume` isn't counted (a drain moves every player at once), and neither are a room's own actions. An IPv6 address counts by its /64, the block one home or phone gets. When Redis can't be asked, the try goes through: the per-pod cap and the per-connection event limit still hold.

Error codes:
- **requests:** `bad_request`, `rate_limited`;
- **connecting** (the message of a failed connection, not a reply): `too_many_connections`, `too_many_attempts`;
- **nicknames:** `bad_nickname` (2–16 Hebrew or Latin letters, digits, spaces, `-`, `_`, `'`), `nickname_blocked`, `nickname_taken`;
- **joining:** `not_found`, `room_full`, `already_started`, `bad_token`, `not_in_room`, `too_many_joins`, `too_many_rooms`;
- **game actions:** `not_host`, `not_enough_players`, `not_allowed`, `not_accepting`, `too_late`, `not_playing`, `not_voting`, `too_many_reports`;
- **the server:** `draining` (reconnect elsewhere; only from servers before ADR 0149, which serve every request while draining), `busy` (too many concurrent changes to one room: retry), `unavailable` (Redis failed: retry).

## Runtime endpoints

| Endpoint | Meaning |
|---|---|
| `GET /healthz` | Liveness: the process serves HTTP. It never checks Redis. |
| `GET /readyz` | 200 when all three Redis connections are up and a write succeeds within 1 s (a write also fails on a read-only replica after a failover); 503 while draining or otherwise, the time it replaces its Redis connections included ([Redis connections](#redis-connections)). New WebSocket connections are refused while it isn't ready. |
| `GET /metrics` | Prometheus |
| `GET /version` | `{ "version": "<sha7>", "node": "v26..." }` |

They answer at these exact paths only, on the port players reach; any other path, and anything under `SOCKET_PATH`, goes to Socket.IO (400 for a request that isn't Socket.IO's). The Ingress sends players only `SOCKET_PATH`, so none of them is public: on the game's domain `/metrics` is the web UI's 404, and `/healthz`, `/readyz` and `/version` are the web UI's own. `make deploy` keeps the Ingress that way, and the integration tests ask for each endpoint under `SOCKET_PATH`.

| Metric | Labels | Meaning |
|---|---|---|
| `game_rooms_active` | `type` | rooms with activity within the room TTL, read from Redis (the same on every pod) |
| `game_rooms_overdue` | | rooms whose phase ended more than 15 s ago and that no pod has advanced, read from Redis (the same on every pod); above 0 for long, the sweepers are stuck or behind (`GameRoomsOverdue` after 5 minutes) |
| `game_advance_lag_seconds` | | how late a room moved to its next phase, from its deadline to the sweeper advancing it (0.25 s of grace included) |
| `game_players_connected` | | sockets on this pod (sum across pods) |
| `game_rounds_total` | | rounds finished (not the canary's) |
| `game_answers_total` | `result` | players' answers (not bots', not the canary's): `valid`, `invalid`, `empty`, `blocked`, `accepted`, `rejected` (unknown answers after the vote) |
| `game_answer_ack_seconds` | | from receiving an answer to acknowledging it (the suggestion lookup comes after); not the canary's answers |
| `game_answer_suggestions_total` | `outcome` | "did you mean …?" lookups: `suggested`, `none`, `failed` (the validator or Redis didn't answer, or the validator has no `/v1/suggest`), `skipped` (16 already in flight on this pod, no free slot for a validator call, or the circuit breaker open) |
| `game_answer_suggest_seconds` | | each lookup: reading the room and asking the validator |
| `game_validation_seconds` | | answer checks: the wait for a slot, every attempt and the pauses between them |
| `game_validator_calls_in_flight` | | calls to the validator in flight from this pod (`VALIDATOR_MAX_IN_FLIGHT` at most) |
| `game_validator_calls_queued` | | calls waiting for a free slot (`VALIDATOR_MAX_QUEUED` at most) |
| `game_validator_calls_refused_total` | `reason` | answer checks, word and category lookups this pod didn't send: `queue_full`, `queue_timeout` (no slot within the call's budget), `circuit_open`. A suggestion not sent counts in `game_answer_suggestions_total{outcome="skipped"}` only |
| `game_validator_retries_total` | `reason` | calls tried again: `connection` (an error before any answer), `status` (502, 503 or 504) |
| `game_validator_circuit_open` | | 1 while the circuit breaker keeps this pod's calls from the validator (open, or half-open with one call trying it). It moves only when a call comes, so on a pod with no calls it stays 1 after the cool-down |
| `game_validator_circuit_opened_total` | | times the breaker opened after failed calls in a row |
| `game_rematches_total` | `outcome` | players moved to a new game with the same players (ADR 0123): `opened` (the first, who hosts it) or `joined` |
| `game_bot_games_total` | | games started with bots in them (ADR 0127) |
| `game_player_reports_total` | | reports of a player that passed the checks and were logged (ADR 0134) |
| `game_leaves_total` | `when` | seats given up with `room:leave` (ADR 0131): `lobby` (before round 1), `game` (during it) or `ended` (from the final ranking) |
| `game_games_started_total` | `mode`, `canary` | games whose first round began (ADR 0141). `mode`: `private`, `public` (quick play with people) or `bots` (any game with bots); `canary`: `"true"` for the synthetic canary's games |
| `game_games_ended_total` | `mode`, `canary`, `outcome` | games that ended: `completed` (every round played), `ended_early` (the final ranking sooner: at most one player still in, or no person in a game with bots) or `abandoned` (the last person left during the game) |
| `game_rounds_finished_total` | `mode`, `canary`, `round` | the rounds `game_rounds_total` counts, by round number: `"01"` to `"10"`, then `"11+"` |
| `game_leaves_in_round_total` | `mode`, `canary`, `round` | the leaves `game_leaves_total{when="game"}` counts, by the round the game was in |
| `game_bot_answers_total` | `result` | bots' answers scored, with `game_answers_total`'s results; `game_answers_total` counts players' answers only |
| `game_synthetic_rooms_total` | | rooms the synthetic canary opened (ADR 0140); `game_rooms_created_total` counts the players' |
| `game_synthetic_rounds_total` | | rounds finished in the canary's rooms; their answers are in no counter and not in the answers stream |
| `game_bot_word_lookups_total` | `outcome` | asking the validator for the bots' words at a round's start: `ok`, `failed` (that round the bots sit out, with no strike) |
| `game_matchmaking_wait_seconds` | | quick play: from joining to the game starting (players only) |
| `game_matchmaking_queue_length` | | players in the open quick-play room |
| `game_filter_blocked_total` | `field` | `nickname` or `answer` |
| `game_ws_disconnects_total` | `reason` | Socket.IO's disconnect reasons |
| `game_redis_errors_total` | | Redis client errors and failed Redis operations (a rate limit that couldn't be checked, and a connection check that failed, included) |
| `game_redis_reconnects_total` | `reason` | Times this pod replaced its three Redis connections (ADR 0163): `readonly` (a write refused by a replica, after a failover), `split` (the publisher and the subscriber reach different servers), `timeout` (two checks in a row without an answer, or a handshake hung for 3 s) |
| `game_redis_memory_used_bytes` | | Redis's `used_memory`, read at each scrape (0 when it can't be read) |
| `game_redis_memory_max_bytes` | | Redis's `maxmemory` (0: no cap); at the cap Redis refuses writes (ADR 0130) |
| `game_rooms_created_total` | `type` | rooms opened: `private` (`room:create`, a rematch's room included) or `public` (quick play) |
| `game_rate_limited_total` | | events refused by the per-connection rate limit |
| `game_address_limited_total` | `limit` | tries refused by a per-address limit (ADR 0130): `connections`, `joins`, `rooms` or `reports` |
| `game_connections_refused_total` | `reason` | WebSocket connections refused: `not_ready` (starting, draining or without Redis), `origin` (not in `ALLOWED_ORIGINS`), `per_ip` (over `MAX_CONNECTIONS_PER_IP`), `rate_limited` (over `RATE_LIMIT_CONNECTIONS`, or a second handshake on one WebSocket) |
| `game_draining` | | 1 during shutdown |

No metric has a label that names a room, a player, a nickname, an answer or an address: the game's counts say how games go, never who played them (ADR 0141, checked by `test/product-metrics.test.ts`). Grafana's "Product" dashboard reads the four game counters above, leaving out the canary's games.

The Node.js defaults come too, event-loop lag (`nodejs_eventloop_lag_seconds`) included. Logs are JSON on stdout, with `room_id` and `round`, and never contain tokens or client addresses. They contain no nicknames or answers either, with one exception: a player report's line (ADR 0134), which carries both players' ids and nicknames and the reported player's answer that round.

## Calls to the validator

One limit per pod covers every call to the validator (ADR 0128):
- **Slots:** at most `VALIDATOR_MAX_IN_FLIGHT` calls in flight; the rest wait in line, first come first served, up to `VALIDATOR_MAX_QUEUED`, and each waits only within its own budget. Past either, the call isn't sent. Suggestions never wait: with no free slot, there's no lookup.
- **Budgets:** an answer's check `VALIDATOR_BUDGET_MS` (4 s), the bots' words 1.5 s, the categories 4 s, a suggestion one attempt of 1 s. Each attempt gets 3.5 s at most.
- **Retries:** only connection errors and 502, 503 and 504, up to 3 attempts for an answer and 2 for words and categories. The pause is the validator's `Retry-After` (it sheds load with `503 busy` and `Retry-After: 1`) plus jitter, a random time in [0, min(1 s, 100 ms × 2^(attempt−1))) or in [0, `Retry-After` / 2) when that's longer. A retry that wouldn't fit the budget isn't sent; a 5xx without `Retry-After` (the validator's database didn't answer) is repeated only with the validator's own 3 s still left; and an attempt that timed out is never repeated.
- **Circuit breaker:** after 5 failed calls in a row (a connection error, a 5xx or an unreadable body, after the retries, or a timeout after a fair time to answer), calls fail at once for 5 s: answers go to the vote, bots sit the round out, categories come from the cache or the list another pod shared, and suggestions are skipped. Calls already waiting in line or between retries stop too. Then the next call tries the validator again; its success closes the breaker. A 4xx, a suggestion's outcome, a refusal by the slots and a timeout cut short by the wait for a slot never count.

What a pod does with the validator shows in `game_validator_*` ([runbook](../../docs/runbooks/game.md#the-validator-is-slow-or-refusing)).

## Configuration

Environment variables, checked at startup; the process exits listing every problem if one is wrong (never their values: URLs can hold passwords). Once started, it logs one `"msg":"settings"` line with the timings and limits it runs with (`LOGGED_SETTINGS` in [`src/config.ts`](src/config.ts)): numbers only, so no URL or other setting that can carry a credential.

| Variable | Default | Notes |
|---|---|---|
| `REDIS_URL` | required | `redis://` or `rediss://`; one Redis, not Redis Cluster (ADR 0019) |
| `VALIDATOR_URL` | required | the validator's base URL, e.g. `http://validator:8080` |
| `VALIDATOR_MAX_IN_FLIGHT` | `32` | 1–1000: calls to the validator in flight from this pod, and so its connections to it (ADR 0128) |
| `VALIDATOR_MAX_QUEUED` | `256` | 0–10000: calls waiting for a slot; past it a call is refused at once and its answer goes to the vote |
| `VALIDATOR_BUDGET_MS` | `4000` | 500–10000: one answer's check in all, the wait for a slot, its attempts and the pauses between them; at most 10 s, under the 15 s lease on a room being evaluated |
| `ALLOWED_ORIGINS` | required | origins allowed to open a WebSocket, comma-separated, exactly as browsers send them (`https://rarebit.example`, no path or trailing slash); `*` allows any (local development only) |
| `GAME_PORT` | `8080` | HTTP and WebSocket, 1–65535 |
| `SOCKET_PATH` | `/socket.io` | change it for path-based previews |
| `ROUND_SECONDS` | `20` | 3–120 |
| `VOTE_SECONDS` | `15` | 2–60, at most: the vote ends once everyone has voted (ADR 0193) |
| `RESULTS_SECONDS` | `5` | the pause after a round's results, the last round's included, 1–60 |
| `MAX_ROUNDS` | `10` | 1–30 |
| `MAX_STRIKES` | `3` | 1–10 |
| `QUICKPLAY_MIN_PLAYERS` | `3` | 2–8 |
| `QUICKPLAY_COUNTDOWN_SECONDS` | `15` | 0–120 |
| `ROOM_TTL_SECONDS` | `7200` | 300–86400: a game's keys expire this long after its last change |
| `LOBBY_TTL_SECONDS` | `600` | 60–86400: the same for a room that hasn't started, or has ended |
| `MAX_CONNECTIONS_PER_IP` | `20` | 1–10000, per pod |
| `RATE_LIMIT_WINDOW_SECONDS` | `60` | 1–3600: the window the four limits below count in, per client address across all pods (ADR 0130) |
| `RATE_LIMIT_CONNECTIONS` | `120` | 1–100000 connection attempts per window |
| `RATE_LIMIT_JOINS` | `30` | 1–100000 seats taken per window |
| `RATE_LIMIT_ROOMS` | `10` | 1–100000 rooms opened (or quick-play rooms started with bots) per window, at most `RATE_LIMIT_JOINS`. The defaults leave room for a class or an office behind one address; the local stack, kind and previews raise these three, since their players and bots share one address. |
| `RATE_LIMIT_REPORTS` | `10` | 1–100000 `player:report` tries per window (ADR 0134): reports are log lines, so a flood can't push other lines out of a pod's log |
| `TRUSTED_PROXY_HOPS` | required | 0–5: how many proxies in front of the pod append to `X-Forwarded-For`: behind the ALB 1, behind the local stack's nginx 1, connected directly 0 (the peer address counts). No default: a wrong value behind a load balancer counts every player as the load balancer's address, and `MAX_CONNECTIONS_PER_IP` then refuses all but a few dozen per pod. |
| `DRAIN_DELAY_SECONDS` | `15` | 0–60: how long readiness fails before players in a room are told to reconnect (those without a seat are told at once) |
| `SHUTDOWN_TIMEOUT_SECONDS` | `10` | 1–300: after that and the 1 s for clients to hear `server:draining`, the process gives up waiting and exits 1 |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error` |
| `GIT_SHA` | `unknown` | what `/version` reports; the image sets it |

## State in Redis

All keys start with `rb:`, with no per-environment prefix (environments get a Redis, or a database number, each); `src/store.ts` lists them.
- **A room:** one JSON value, changed only by a compare-and-set script. The same script moves the room's entry in the `rb:deadlines` sorted set, so a crash can't leave a room without its timer.
- **Answers, votes and resume-token hashes:** small hashes beside it. Answers and votes are checked and written in one script, against Redis's clock.
- **Timers:** every pod sweeps `rb:deadlines` every 200 ms. It takes a 15 s lease on a due room, advances it only if the room is still in the state it read, then puts the room's entry back at its real deadline or removes it. A transition happens once even when two pods race, and an entry for a room that's gone is removed by the first sweep that reaches it. The sweep needs only the command connection: with pub/sub down, a pod still advances rooms (its own players get the events; the others catch up with `room:sync`).
- **Answer events** (ADR 0148): every scored answer goes to the stream `rb:answers` (trimmed near 100,000 entries) for the data pipeline, written by the same script as its round's result: with the result or not at all, even if the pod dies or Redis's connection drops. One entry per answer of a person, never a bot's (ADR 0127) or the canary's (ADR 0140), its fields in this order:

  | Field | Value |
  |---|---|
  | `answer_id` | `<room>:<round>:<player>`: unique per answer (a player id is new for every seat). Ingest keeps one row per id, so an entry read twice is stored once. |
  | `room` | the room's code |
  | `room_type` | `private` or `public` |
  | `round` | the round's number, from 1 |
  | `category` | the category's id |
  | `letter` | the round's letter |
  | `player` | the seat's player id |
  | `answer` | as stored (trimmed, spaces collapsed); empty for a blocked answer |
  | `verdict` | `valid`, `invalid`, `empty` or `blocked`; for an answer the room voted on, `accepted` or `rejected` |
  | `points` | the points it scored |
  | `at` | when the round's result was written, ISO 8601 |
  | `key` | the validator's key the answer was scored with (ADR 0169): the normalized form ingest stores. Empty for a blocked or empty answer, for one scored while the validator was down, and for a round a game pod from before ADR 0169 scored. Never in what the players see. |

  `apps/ingest/testdata/answer-event.json` is a sample entry, the contract with ingest: the game's tests check its fields and their order against what the game writes, and ingest's tests read it. The stream's own entry ids are Redis's (time-based); `answer_id` is the one to deduplicate on. A stream key that refuses an entry (a key of another type) doesn't hold the round up: the result is written and `game_redis_errors_total` counts the refusal.
- **Rate limits:** one counter per limit and client address, `rb:limit:<limit>:<address>` (`src/limits.ts`), which expires with its window.
- **Memory:** a room's keys expire `LOBBY_TTL_SECONDS` after its last change before the game starts and after it ends, `ROOM_TTL_SECONDS` during it; plus the stream and the rate-limit counters.

The Redis it runs on must use `maxmemory-policy noeviction`, with a `maxmemory` cap (ADR 0130): an evicted room key ends a game, so a full Redis refuses writes instead. Then no room can be created or advanced, and `/readyz` fails on its write (`GameRedisMemoryHigh` warns at 70%). Memory comes back as keys expire: lobbies within `LOBBY_TTL_SECONDS`, games that can no longer move within `ROOM_TTL_SECONDS`. The game reads the policy (`CONFIG GET maxmemory-policy`) each time its command connection connects, and logs a warning, once per finding, when it isn't `noeviction` or can't be read (a managed Redis may refuse `CONFIG`); it starts anyway.

Redis keeps nothing on disk (ADR 0163): a Redis restart ends every running game (players get `not_found` on resume) and loses the answer events the pipeline hasn't read yet.

## Redis connections

Each pod holds three connections, all named for `CLIENT LIST` (`rarebit-game:<pod>`, `...:sub`, `...:pub`): commands, and the Socket.IO adapter's subscriber and publisher. node-redis reconnects one whose socket breaks, with a backoff of up to 2 s. What it doesn't notice, `src/redis.ts` does (ADR 0163):
- **Every command has a 1 s deadline.** One still unanswered fails, and the event's reply says `unavailable` (clients resend).
- **A probe every second:** `SET rb:ready:<pod>` on the command connection, then a message on `rb:probe:<pod>` from the publisher, which this pod's subscriber must get back, each step within 1 s.
- **A refused write (`READONLY`: Redis failed over, and this connection reaches the old primary, now a replica), a probe message no subscriber of this pod got (the publisher and the subscriber on different servers), two probes in a row that didn't answer within 1 s, or a handshake that hasn't finished 3 s after its TCP connection came up** replaces all three: the same client objects, closed and opened again, so the adapter keeps its rooms and node-redis resubscribes its channels. A connection node-redis was still connecting stays closed 2.5 s first, until its own connect loop has stopped. At once the first time; within a minute of the last time, after 1 s, doubling up to 30 s (5 s after a refused write); one that waited checks once more, and keeps connections that work again. Readiness fails from the decision until the new connections are ready, and the sweep stops (except for a split); liveness never fails. Each time logs `replacing the redis connections` and counts in `game_redis_reconnects_total`.
- **A deadline counts from the command's write (node-redis writes in an immediate after the call), and only after the I/O that arrived meanwhile is read,** so a stall of the process itself (a garbage collection) doesn't fail commands Redis answers in time.

## Shutdown

On SIGTERM:
1. Readiness fails, new WebSocket connections are refused, and this pod stops advancing rooms (the others take over). Connections that hold no seat (a player on the home screen, or one who just left a room) get `server:draining` at once and reconnect to another pod; one with a request in flight gets it right after the reply (ADR 0149).
2. It keeps serving the connections still here for `DRAIN_DELAY_SECONDS`, long enough for the readiness probe to fail and the load balancer to stop sending new connections. Every request is still served: a player who creates or joins a room meanwhile gets the room, then resumes it elsewhere with everyone else. A connection that ends up without a seat (it left its room) is moved after that reply. Rooms it was advancing finish meanwhile, or are left to other pods after 2 s.
3. It sends `server:draining` to the rest; clients reconnect, and resume on another pod from Redis.
4. A second later it closes the sockets and Redis, and exits 0. A second SIGTERM exits at once; if closing takes longer than `SHUTDOWN_TIMEOUT_SECONDS`, it exits 1.

The pod's `terminationGracePeriodSeconds` must exceed `DRAIN_DELAY_SECONDS + 1 + SHUTDOWN_TIMEOUT_SECONDS` (26 s with the defaults; 30 leaves a margin), so the process ends on its own before the kubelet's SIGKILL. WebSocket connections idle for longer than the load balancer's idle timeout are kept alive by Socket.IO's 10 s pings.

## Build and test

```bash
make game              # npm ci (scripts disabled), tsc type check, unit tests, build to dist/
make game-integration  # the Redis tests, against a throwaway redis:8.10.3-alpine container (Docker)
make game-image        # the container image (apps/game/Dockerfile), tagged rarebit-game:dev
make game-image-smoke  # the image, non-root and read-only, against a throwaway Redis (needs make game first)
```

The unit tests cover:
- the rules (scoring, strikes, elimination, the end, winners, ties, the vote, picking rounds, nicknames);
- the vote (`vote.test.ts`): every vote counted, a changed one once, ties and no votes, the count in the results and never in the answers stream; its early end, and who it waits for: a player out of the game, but no bot, no author on their own answer, nobody who left, and only 5 seconds for one who dropped; everyone's page reloading in the middle of a vote; two last votes at once on two pods, a check that comes a round late, and one that fails;
- the filter: a table of spellings it must block and innocent text it must let through (`test/filter-cases.ts`), every word in `data/categories` as an answer, every bot name, and the list file itself;
- config (origins included);
- the drain's first step (`drain-move.test.ts`): connections without a seat told to move, once; seated ones and ones still waiting for a reply left alone;
- the validator client against a fake HTTP server: retries, a 503, a validator that never answers, a body that isn't JSON; the categories cache, its fallback, an empty list, one request for many callers, no new request for 5 s after a failure;
- the validator client's limits (`validator-load.test.ts`): the calls in flight capped, the queue refusing past its length and its budget, the slot back after a stalled body, a shed 503 retried after `Retry-After` plus jitter, retries spread by jitter with and without `Retry-After`, no retry that wouldn't fit the budget, after a timeout or after a slow 503 without `Retry-After`; the breaker opening, failing calls at once, stopping the calls in line, closing after one probe and handing the probe on, ignoring a 4xx and a timeout the queue caused; suggestions that never wait or move it; and a round whose validator never answers ending within the budget, then at once while the breaker is open.

The Redis tests run game servers in one process as pods:
- a whole game with the players on different pods;
- a pod shut down mid-round while the other finishes the round;
- the vote: in a private room, and in quick play with everyone behind one address, ended by two last votes at once on two pods, or a moment after the last voter's connection drops, unless they come back in time and vote; votes an older pod wrote (`<owner>:<voter>:<address hash>`, from before ADR 0193) counted once;
- quick play across pods;
- the drain: connections without a seat moved at once, a join during the drain served, a player who leaves moved after the reply, the seated ones moved when the delay ends;
- leftover deadline entries (more than a sweep's batch) that would otherwise block every room;
- Redis dropping every connection mid-round;
- the publishing connection down and refused for a while: broadcasts fail without crashing, the round still starts, readiness fails until it's back;
- an answer just before the deadline counts, one just after gets `too_late`;
- a blocked answer's text in no result, state or stream entry;
- one seat per connection; a new token on resume, and the older connection closed across pods;
- the failed-join limit and the per-address connection limit;
- the lobby and game TTLs;
- origins, offensive nicknames, and the metrics.

The cross-pod test fails without the Redis adapter (checked).

The image smoke test checks the image's contract (below), then, against a throwaway Redis: a bad config exits 1 without printing values; `/readyz`, `/healthz`, `/version` (matching the image's revision label) and `/metrics`; a room created and read back over Socket.IO (`test/smoke-client.ts`); `check-ready` inside the container; one process, `node` itself; and a SIGTERM drain that exits 0.

Run it locally: `npm run build && REDIS_URL=redis://127.0.0.1:6379 VALIDATOR_URL=http://127.0.0.1:8080 ALLOWED_ORIGINS='*' TRUSTED_PROXY_HOPS=0 npm start` in `apps/game`, or the image (`make game-image`) with the same variables. The whole stack, two replicas behind nginx included, runs with `make up` ([compose/](../../compose/README.md)).

## Image

[`Dockerfile`](Dockerfile) ([ADR 0022](../../docs/adr/0022-game-image-distroless-nodejs.md)): built on `node:26.15.0-trixie-slim` (`npm ci`, `tsc`, `npm prune --omit=dev`), run on `gcr.io/distroless/nodejs26-debian13:nonroot`. Both are pinned by digest. The build context is the repo root, limited to the six paths in [`Dockerfile.dockerignore`](Dockerfile.dockerignore).

The contract, checked by `make game-image-smoke`:
- user `65532:65532` (numeric), a read-only root filesystem, no capabilities needed; no shell, no npm;
- `ENTRYPOINT ["/nodejs/bin/node", "/app/dist/main.js"]`: Node is PID 1 and gets SIGTERM itself. Kubernetes `args:` are passed to the server; replacing it takes `command:`;
- `/version` reports the `GIT_SHA` build arg (`make game-image` passes the commit, with `-dirty` for uncommitted changes);
- the built server and its production dependencies only; nothing world-writable, setuid or setgid;
- the image runs the Node release `.mise.toml` pins, and its build stage uses it too: a new digest of the runtime base that moves Node fails here until `.mise.toml` and the build stage move with it;
- at most 230 MB unpacked (it's about 201 MB, 150 MB of which is the Node binary).

Settings the deployment must get right:
- **Probes:** `httpGet` on `/healthz` (liveness) and `/readyz` (readiness), with `timeoutSeconds: 2` or more on readiness: `/readyz` waits up to 1 s for its Redis write, and the kubelet's default timeout is 1 s. The image has no shell, so `exec` probes and `preStop` hooks that run a shell can't work.
- **`TRUSTED_PROXY_HOPS: 1`** behind Traefik (the server, kind) and behind the ALB (prod), so `MAX_CONNECTIONS_PER_IP` counts players, not the proxy's addresses. `game_connections_refused_total{reason="per_ip"}` rising means the cap or the hops are wrong.
- **Command health checks** (docker compose): `["/nodejs/bin/node", "/app/dist/check-ready.js"]`, which exits 0 when `/readyz` answers 200 within 2 s.
- **`terminationGracePeriodSeconds`:** more than `DRAIN_DELAY_SECONDS + 1 + SHUTDOWN_TIMEOUT_SECONDS` (Shutdown, above).
- **Stack traces in source:** the logs carry error messages, not stacks. To map Node's own stack traces back to the TypeScript, set `NODE_OPTIONS=--enable-source-maps`; the source maps are in the image.
