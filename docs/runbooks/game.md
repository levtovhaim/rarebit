# Runbook: game not ready, or rounds stall

- **Alert(s):** [`GameNotReady`](#gamenotready) (page), [`GameConnectionsRefused`](#gameconnectionsrefused), [`GameRedisErrors`](#gamerediserrors), [`GameAddressLimited`](#gameaddresslimited), [`GameRedisMemoryHigh`](#gameredismemoryhigh), [`GameAnswerAckSlow`](#gameanswerackslow) and [`GameRoomsOverdue`](#gameroomsoverdue) (tickets), from [`deploy/platform/alerts/game.yaml`](../../deploy/platform/alerts/game.yaml). The answer SLO has [its own runbook](answer-ack-slo.md), and so does [scaling](autoscaling.md).
- **Service:** [`catalog/game.yaml`](../../catalog/game.yaml)
- **Severity:** page (nobody can play)
- **Last fired on purpose:** 2026-12-01, on kind: `GameNotReady` (Redis writes paused for 200 s: both pods unready within 30 s, firing after 2 minutes, resolved when the pause ended) and `GameConnectionsRefused` (bots from a page origin the game does not allow, about 19 refused a second for 16 minutes: firing after 10 minutes). `GameRedisErrors` (Redis dropped the game's client connections every 20 s for 7 minutes under a `bots load` run: firing after 5 minutes, resolved once the drops stopped) and `GameAnswerAckSlow` (Redis paused writes 400 ms out of every 500 ms for 15 minutes under load: firing after 10 minutes, resolved within 5 minutes of the end). Before that, 2026-11-25, in the integration tests:
  - a game pod shut down mid-round: the other pod finished the round, and the players resumed there;
  - Redis dropped every client connection mid-round: the pod reconnected, finished the round, and was ready again;
  - Redis refused the publishing connection's reconnect for a while: broadcasts failed (`couldn't publish to other pods`), the round still started, readiness was 503 until the connection was back;
  - 25 deadline entries for rooms that no longer exist: the sweep removed them and the next game started on time;
  - a drain: readiness 503 at once, `server:draining` at once to the connections without a seat and to the players in rooms after the drain delay (ADR 0149).

  And 2026-12-12 and 12-13, in the integration tests (`apps/game/test/redis-failover.integration.test.ts`, ADR 0163):
  - Redis failed over to its replica mid-round (the replica promoted, the old primary made a replica of it, the address moved): both pods replaced their connections at their first refused write (`game_redis_reconnects_total{reason="readonly"}`), were ready again, and the game finished on the new primary;
  - every packet to Redis dropped, connections kept open: an event got its reply after 1 s, the connections were replaced after 3.1 s (`reason="timeout"`); with Redis hanging for 5 s, new connections included, the pods were ready again 5.3 s after it answered, and the game finished;
  - every client paused for 10 s (`CLIENT PAUSE ALL`), then let go: the pods replaced their connections, and afterwards Redis had exactly their six, each broadcast delivered once;
  - a pod's event loop blocked for 1.2 s nine times in a row, in a timer, an I/O callback and an immediate in turn: no command failed and no connection replaced;
  - the publishing connection on one Redis and the subscribing one on another: replaced within a probe (`reason="split"`).

  And 2026-12-15, in the same tests: a starting pod's subscribing connection dropped before Redis had confirmed its subscriptions: the pod subscribed again and only then was ready, and heard the other pod. Before that fix such a pod was ready and never heard the other pods again (#470).

## What it means

- `/readyz` is 503 when:
  - the pod is draining (SIGTERM; expected during rollouts);
  - or the pod is starting, and Redis hasn't confirmed its subscriptions to the other pods' broadcasts yet (it tries again until Redis does);
  - or one of its three Redis connections is down (while the pod replaces them after a failover or a hang, too: ADR 0163), or a write to Redis didn't succeed within 1 s (a read-only replica after a failover fails it too). A pod that isn't ready also refuses new WebSocket connections.
- Rounds stall when no pod advances them:
  - no game pod has a working Redis connection;
  - or every pod is draining;
  - or a pod died while advancing a room. That holds its 15 s lease, and the room waits that long once.
- A round can't *start* without the playable categories. Each pod caches the validator's list for a minute and shares the last one through Redis (`rb:categories`, kept an hour). With neither, the room retries after 2, 4, 8, then every 10 s, and its state shows `notice: "waiting_for_categories"`.
- Rounds go on but every answer goes to the vote: the validator is down or failing (answers it can't judge count as unknown), or this pod stopped asking it: its circuit breaker is open, or its slots are full ([below](#the-validator-is-slow-or-refusing)).
- No "did you mean …?" offers (ADR 0050). Answers still count; only the offers are missing.
  - `game_answer_suggestions_total{outcome="failed"}` rises with the log line `no suggestion: the validator didn't answer`: the validator is down or slower than 1 s.
  - The same with `no suggestion: couldn't read the room`: Redis failed (`game_redis_errors_total` rises too).
  - `failed` rises with neither log line: the validator answered with an error. A 404 on `/v1/suggest` means it's older than the feature (during a rollout); a 503 means it refused the lookup to protect validation (`validator_suggestions_total{outcome=~"busy|timeout"}`, [validator runbook](validator.md)).
  - `skipped` rises: this pod already has 16 lookups in flight, or no free slot for a validator call, or its circuit breaker is open: the validator is slow or failing for everyone ([below](#the-validator-is-slow-or-refusing)).

## Impact on players

- **No ready pod:** nobody can join, and connected players' actions fail with `unavailable`.
- **Over a per-address limit** (ADR 0130): a player sees in Hebrew that too many came from their network, and tries again once the window (a minute by default) ends: `too_many_attempts` (connections; the page keeps retrying by itself), `too_many_joins` (seats taken), `too_many_rooms` (rooms opened), `too_many_reports` (reports of a player, ADR 0134). Everyone behind one shared address shares the count.
- **"We all voted yes and it was rejected"** (ADR 0193): every vote counts, in every room, and the round's results show the count beside the verdict. A tie rejects, and so does a vote nobody cast in time. The vote is open for `VOTE_SECONDS` (15) at most, and ends sooner once everyone has voted. A vote that always takes its whole time has someone connected who isn't voting; one that always takes 5 seconds more than the last vote has a player whose connection dropped and who didn't leave. That's how it should work.
- **Redis full:** Redis refuses every write (`noeviction`): no room can be created or moved on, every game pod fails readiness, `GameNotReady` pages, and the load balancer stops sending players: the game is down. Keys still expire, lobbies within 10 minutes, but games in progress can't move, so theirs take up to `ROOM_TTL_SECONDS` (2 hours). Fix has the faster way back.
- **A stalled room:** its countdown reaches zero and nothing happens. Clients ask with `room:sync` after 1.5 s.
- **Validator down:** every answer needs a vote, so rounds are slower but still scored. In a game with bots and no second person to vote, those answers are rejected with no strike, and the bots sit the round out (ADR 0127). New rounds start as long as some pod has the categories cached or shared.
- **A rollout:** every new pod starts at once (`maxSurge: "100%"`, ADR 0106), the old ones drain together once the new ones are ready, and each player reconnects once, onto a new pod: a pause of the client's 0–2 s jitter plus the reconnect (the old pod keeps serving its players through the drain delay). The bots count it (`players_by_reconnects` in a run's summary; `docs/benchmarks/game-load.md`).

## Diagnose (first 5 minutes)

1. Which pods are ready, and why the others aren't:
   ```bash
   kubectl -n <namespace> get pods -l app.kubernetes.io/name=game
   kubectl -n <namespace> logs <pod> --since=10m | grep -E '"level":"(warn|error)"'
   ```
   Log lines (`msg`) and what they point at:
   - `redis error`, `sweep failed`, `couldn't publish to other pods`, `clock sync failed`: Redis is down, unreachable or failing over. Check Redis and NetworkPolicies.
   - `replacing the redis connections` (with `reason` and `wait_ms`): the pod closes its three Redis connections and opens them again (ADR 0163). `readonly`: a write went to a replica (a failover); `timeout`: two checks in a row got no answer within 1 s, or a connection hung in its handshake for 3 s; `split`: the publishing and subscribing connections reach different servers. Once after a failover is expected. Again and again, with `wait_ms` growing (to 5000 for `readonly`, 30000 otherwise): the address still leads to a replica, or Redis still hangs ([Fix](#fix)). `redis answers again: keeping the connections` (info): a replacement that waited its turn found the connections working again and kept them. `redis connection check failed`: a check failed another way, usually a connection that dropped (node-redis reconnects it).
   - `redis may evict keys when full, ending games` (with `maxmemory_policy`): this Redis may drop a game's keys; set `maxmemory-policy noeviction` on it (ADR 0130). `couldn't read redis's maxmemory-policy`: `CONFIG GET` is refused there (a managed Redis); check its policy another way. Both are logged once per finding, at a connection.
   - `advancing the room failed` (with `room_id`): one room's transition failed; another sweep retries it after the lease (15 s).
   - `no verdict from the validator: the room votes on the answer` (its `why`: `timeout`, `connection`, `status` with the `status`, `unreadable`), `no categories from the validator; trying again`: the validator, see [its runbook](validator.md) and [below](#the-validator-is-slow-or-refusing).
   - `the validator keeps failing: answers go to the vote without asking it`: this pod's circuit breaker opened (ADR 0128); `the validator answers again` when it closes.
   - `categories unavailable, using the cached list` or `... the list another pod shared`: the validator is down, and rounds still start from the last good list.
   - `unhandled rejection`: a bug; the pod keeps serving. Open an issue with the line.
2. Rooms past their deadline. A room being advanced has its entry pushed 15 s ahead, so an entry more than 15 s overdue means nobody is sweeping it. `max(game_rooms_overdue)` counts them (read from Redis at each scrape, the same on every pod), and `histogram_quantile(0.99, sum by (le) (rate(game_advance_lag_seconds_bucket[5m])))` shows how late rooms move on (0.25 s is on time: the sweeper's grace). To list them:
   ```bash
   redis-cli ZRANGEBYSCORE rb:deadlines -inf "$(( $(date +%s%3N) - 15000 ))" WITHSCORES
   redis-cli --scan --pattern 'rb:lease:*'        # who is advancing what (value = pod id)
   ```
3. Which pod holds which connection: `redis-cli CLIENT LIST | grep rarebit-game` (each is named `rarebit-game:<pod>`, `...:sub` or `...:pub`).
4. One room: `redis-cli GET rb:room:<CODE>`. It's JSON: `phase`, `round`, `deadline` (epoch ms, Redis's clock), `notice`, the players; an ended room's `rematch` is the new game with the same players: its code and who moved (ADR 0123). In a game with bots, each bot is a player with `"bot":true`, and `botAnswers` holds the running round's planned answers with that round's number (ADR 0127).
5. Metrics (PromQL):
   - `sum(rate(game_redis_errors_total[5m]))` rising;
   - `sum by (reason) (increase(game_redis_reconnects_total[15m]))`: how often pods replaced their Redis connections, and why (ADR 0163);
   - `min(game_draining) == 1`: every pod is draining;
   - `sum(rate(game_answers_total{result=~"accepted|rejected"}[5m]))` spiking: the validator is out and everything goes to the vote.
   - `max(game_validator_circuit_open) == 1`, or `sum by (reason) (rate(game_validator_calls_refused_total[5m])) > 0`: pods aren't asking the validator ([below](#the-validator-is-slow-or-refusing)).
   - `sum by (outcome) (increase(game_games_ended_total{canary!="true"}[1h]))` against `sum(increase(game_games_started_total{canary!="true"}[1h]))`: how games end (ADR 0141; the "Product" dashboard). After a release, `abandoned` rising, or `game_rounds_finished_total` falling off at one round, points at a screen players give up on. Compare `increase()` over a range, never the live pods' raw counters (an instant `sum(game_games_ended_total)`): each pod counts from 0 after a rollout, and any pod may end a game, so a game running across a rollout shows its end on a new pod and its start only on a pod that's gone. Raw sums can then show more games ended than started; over a range, `increase()` still counts the old pods' series.
   - `sum by (when) (increase(game_leaves_total[1h]))`: players leaving rooms (ADR 0131). `game` is a leave during a game; a jump in it right after a release can mean a game screen is broken and players give up.
   - `sum by (reason) (rate(game_connections_refused_total[5m]))`: players turned away. `not_ready`: pods starting, draining or without Redis. `origin`: the page's origin isn't in `ALLOWED_ORIGINS`. `per_ip`: over `MAX_CONNECTIONS_PER_IP`; if many players hit it at once, check `TRUSTED_PROXY_HOPS` is 1 behind the ALB (with 0, every player counts as the load balancer's address). `rate_limited`: over the address's `RATE_LIMIT_CONNECTIONS` (ADR 0130).
   - `sum by (limit) (rate(game_address_limited_total[5m]))`: tries refused by the per-address limits, by `limit` (`connections`, `joins`, `rooms`, `reports`); `sum by (type) (rate(game_rooms_created_total[5m]))`: rooms opened.
   - `max(game_redis_memory_used_bytes) / max(game_redis_memory_max_bytes)`: how full Redis is.

### The validator is slow or refusing

Each pod caps its calls to the validator, retries some of them within a budget, and stops asking while the validator keeps failing (ADR 0128, apps/game/README.md → Calls to the validator). The answers it can't check go to the room's vote. Which part acted:

| Metric (PromQL) | What it means | What to do |
|---|---|---|
| `max(game_validator_circuit_open) == 1`; `increase(game_validator_circuit_opened_total[15m])` | A pod's breaker opened after 5 failed calls in a row: for 5 s at a time its answers go to the vote without a request, then one call probes. Open on every pod: the validator is down or failing. The gauge moves only when a call comes: on a pod with no games it stays 1 until the next call, so look at pods with calls (`rate(game_validation_seconds_count[5m]) > 0`) | The [validator runbook](validator.md). The breakers close by themselves on the first good probe |
| `sum by (reason) (rate(game_validator_retries_total[5m]))` | `status`: the validator answered 502, 503 or 504 (`validator_requests_shed_total` rising there: it's shedding load); `connection`: no connection (pods restarting, a NetworkPolicy, DNS) | Shedding: more validator replicas, not a higher limit per replica (ADR 0128 → How the limits relate). Connection errors: the validator's pods and Service |
| `sum by (reason) (rate(game_validator_calls_refused_total[5m]))` | Answers, words and categories only (skipped suggestions count in `game_answer_suggestions_total`). `queue_full`: more than `VALIDATOR_MAX_IN_FLIGHT` + `VALIDATOR_MAX_QUEUED` calls at once on a pod; `queue_timeout`: calls waited a whole budget for a slot, so the validator holds them long (`game_validation_seconds`); `circuit_open`: the breaker, above | A burst: more game pods (KEDA scales on players) or a higher queue. Slow answers: the validator's latency (`validator_http_request_duration_seconds`) and its database |
| `max(game_validator_calls_in_flight)` near `VALIDATOR_MAX_IN_FLIGHT` for minutes, `game_validator_calls_queued` above 0 | The pod's slots stay full: the validator answers slower than the game asks | As `queue_timeout` above |

### Reading player reports

A player can report another player in the room from the game (ADR 0134). Each report is one log line on the pod that took it, which Alloy sends to Loki (ADR 0139): read it in Grafana for up to a day, whatever happened to the pod ([logs.md](logs.md)). Explore, data source Loki:

```logql
{namespace="rarebit", app="game"} | json | msg = "player reported"
```

Without Loki (it's down, or the line is older than its retention), `kubectl logs` still reads the pods that are left:

```bash
kubectl -n <namespace> logs -l app.kubernetes.io/name=game --prefix --since=24h --tail=-1 --max-log-requests=10 | grep '"msg":"player reported"'
```

Each line has `room_id`, `room_type`, `round`, `phase`, `reporter_id` and `reporter_nickname`, `reported_id` and `reported_nickname`, and `reported_answer`: the reported player's answer that round as the game stored it (blocked text included; empty before round 1 or before they answered). There's no free text. `sum(increase(game_player_reports_total[1d]))` counts them. A player can't be banned (there are no accounts); what a report can lead to is a word added to the filter's list (ADR 0129) or a rule change.

## Alerts

Each alert links to its section here (ADR 0100). A page is `severity: critical`, a ticket `severity: warning`; [alerts.md](alerts.md) says where they go and how to silence one.

### GameNotReady

No game pod in the namespace has been ready for 2 minutes: nobody can join. Start with Diagnose step 1 (which pods, and their log lines), then Fix. A rollout never causes it: `maxUnavailable: 0` keeps the old pods until the new ones are ready. Nor does a new environment: the alert waits until the Deployment is 10 minutes old (ADR 0113), the time to get a node, its Secret and Redis, so a game that never gets ready pages 12 minutes after its Deployment was created. A Deployment deleted and made again gets the same 10 minutes. To fire it on purpose ([alerts.md](alerts.md)), use a Deployment older than that.

### GameConnectionsRefused

More than 3 connections a minute refused for 10 minutes, labeled with the `reason` (Diagnose step 5):
- `origin`: the page the players opened isn't in `ALLOWED_ORIGINS` (on the server, `deploy/envs/ovh/game/values.yaml`; on kind, `deploy/envs/kind/game/values.yaml`; in prod, the ConfigMap `game-origin` from [eks.md](eks.md)).
- `per_ip`: over `MAX_CONNECTIONS_PER_IP`. Many players at once behind Traefik or the ALB: check that `TRUSTED_PROXY_HOPS` is 1. A load test from one address: raise the cap on the target for the test.
- `not_ready`: some pod is unready while clients reach it, for longer than a rollout. Usually one pod without Redis (Diagnose step 1).
- `rate_limited`: one address keeps opening connections past `RATE_LIMIT_CONNECTIONS` a window, or a client sends a second handshake on one WebSocket (our clients never do): see [GameAddressLimited](#gameaddresslimited), the same diagnosis.

### GameRedisErrors

`game_redis_errors_total` has risen for 5 minutes while the pods stay ready: Redis answers some commands and fails others, or one connection flaps. Diagnose steps 1 and 3 (the log lines `redis error`, `sweep failed`, `couldn't publish to other pods`; which pod holds which connection), then Fix by cause. A Redis that's down makes the pods unready instead, and `GameNotReady` fires.

One cause that isn't a flapping Redis: `couldn't append answers to the stream` with `WRONGTYPE` on every round means `rb:answers` is a key of another type (written by hand, or by another tool on the same database). Rounds go on, and their answer events are lost (ADR 0148). Check with `redis-cli TYPE rb:answers` (expect `stream`); a key of another type holds nothing the pipeline needs, so delete it, and the next round's result creates the stream again.

### GameAddressLimited

Tries refused by a per-address limit (`limit`: `joins`, `rooms` or `reports`) at more than 3 a minute for 10 minutes (ADR 0130). The limits count in Redis, per client address (an IPv6 address by its /64) and window, across every pod. Tell a script from a crowd:
- Which addresses, and how far over: `redis-cli --scan --pattern 'rb:limit:*'`, then `GET` and `PTTL` on the ones that matter. A count far above the limit (hundreds where the limit is 10) is a script; one just over it, with players reporting the message, is a shared address (a school, a mobile carrier's NAT).
- Rooms opened against players: `sum by (type) (rate(game_rooms_created_total[5m]))` next to `game_players_connected`. Rooms rising with few players is a script.
- Many addresses each just under the limit (rooms rising, few refusals) is an attack the per-address limits can't stop: watch [GameRedisMemoryHigh](#gameredismemoryhigh), and see Fix.

A script needs nothing: it stays refused, and Redis holds one small key per address and limit. Real players refused: raise the limit in the environment's game values (`RATE_LIMIT_JOINS`, `RATE_LIMIT_ROOMS`, `RATE_LIMIT_CONNECTIONS`, `RATE_LIMIT_REPORTS`, `RATE_LIMIT_WINDOW_SECONDS`; apps/game/README.md), a change through a pull request. A load test from one machine gets refused too: raise the limits on its target for the test, or run the bots in the cluster (each pod its own address).

### GameRedisMemoryHigh

Redis is over 70 % of its `maxmemory` (160 MB in `deploy/apps/redis/values.yaml`) for 5 minutes. It refuses writes when full rather than evict a key (ADR 0130), so the game stops there. What fills it:
```bash
redis-cli INFO memory | grep -E '^(used_memory_human|maxmemory_human|mem_fragmentation_ratio):'
redis-cli INFO keyspace
redis-cli --scan --pattern 'rb:room:*' | grep -Ec '^rb:room:[A-Z0-9]{6}$'   # rooms (not their token, answer and vote keys)
redis-cli XLEN rb:answers                                # the answers stream, trimmed at about 100,000
redis-cli --bigkeys
```
- Many rooms with few players: rooms opened from many addresses (see [GameAddressLimited](#gameaddresslimited)). Lower `RATE_LIMIT_ROOMS` or `LOBBY_TTL_SECONDS` (a pull request); for an attack from many addresses, a rate rule at the load balancer (AWS WAF, not set up: a cost decision).
- Real players, many games: Redis needs more room. Raise its memory limit and `--maxmemory` together, keeping `maxmemory` about 60 % of the limit (overhead and fragmentation), a pull request to `deploy/apps/redis/values.yaml`.
- `rb:answers` large: the stream is trimmed at about 100,000 entries; nothing reads it yet.

Never switch to an eviction policy to make room: it would drop running games' keys without a word.

### GameAnswerAckSlow

The p95 of answer acknowledgement has been over 250 ms for 10 minutes. The acknowledgement waits for the answer's write to Redis, not for the validator (answers are validated when the round ends), so look at Redis first: `GameRedisErrors`, Redis's own latency, the node it runs on. Then the game pods' CPU (Node.js runs on one thread, so a pod at a full core queues every event) and `game_players_connected` per pod: more players per pod than the autoscaling target means scaling lags ([autoscaling.md](autoscaling.md)). The SLO's budget-burn alert says what it costs ([answer-ack-slo.md](answer-ack-slo.md)).

### GameRoomsOverdue

Some rooms' phase ended more than 15 s ago and no pod has moved them on, for 5 minutes: their players see the timer run out and nothing happen. A pod advancing a room pushes its deadline entry 15 s ahead, so a room that late was missed by every pod, not just reached late. Diagnose step 2 lists the rooms and who holds their leases. Then, by what the log and the metrics show:
- **`advancing the room failed` again and again with the same `room_id`** (Diagnose step 1): that room fails each time a pod advances it, and the next sweep tries again. It's a bug, in the engine or in that room's state. Each failure also counts in `game_redis_errors_total`, so `GameRedisErrors` fires with it. The other rooms still move on. Open an issue with the room's JSON (Diagnose step 4); its players can start a new game, and the room expires within `ROOM_TTL_SECONDS` (2 hours).
- **`sweep failed` on every pod:** the sweep can't read Redis. See [GameRedisErrors](#gamerediserrors) and Fix.
- **The count grows with the load**, and the p99 of `game_advance_lag_seconds` (Diagnose step 2) climbed past a few seconds before it: the sweep can't keep up. Every 200 ms each pod reads the 20 oldest rooms that are due, and a claim in Redis decides which pod advances each one, so more pods (their sweeps fall at different moments) get through more. Check scaling ([autoscaling.md](autoscaling.md)) and the pods' CPU: a pod at a full core sweeps late.
- **A lease (`rb:lease:<CODE>`) that doesn't go away:** a pod's lease expires within 15 s, and another pod takes the room. One with no expiry (`redis-cli PTTL rb:lease:<CODE>` answers `-1`: set by hand, never by a pod) blocks every pod's claim on that room for good. Deleting that key lets the next sweep move the room on. It changes state, so a human runs it or approves the exact command: `redis-cli DEL rb:lease:<CODE>`.

## Fix

| Cause | Fix |
|---|---|
| Redis full (`OOM command not allowed when used memory > 'maxmemory'` in the game's log, every pod unready) | Find what fills it and stop it ([GameRedisMemoryHigh](#gameredismemoryhigh)). By itself it recovers as keys expire: lobbies within `LOBBY_TTL_SECONDS` (10 minutes), but stuck games only within `ROOM_TTL_SECONDS` (2 hours). Faster, state-changing (rule 2: a human runs it or approves the exact command): give Redis room for the moment, `redis-cli CONFIG SET maxmemory 180mb` (still under its 256 Mi limit; the next Redis restart, which ends every game anyway, goes back to 160 MB), so writes and the pods' readiness checks pass again; then fix the cause by pull request. Deleting keys by hand ends games: a last resort. |
| Redis down | Restore Redis (its own runbook). The game reconnects by itself, with backoff of up to 2 s; rooms resume from their keys. Without Redis persistence, a restart has lost every running game: players get `not_found` on resume and start a new one. |
| Redis failed over to a replica (`replacing the redis connections` with `reason: readonly`) | Nothing, when the Service now leads to the new primary: each pod replaces its connections at its first refused write, and is ready again within seconds (ADR 0163, tested 2026-12-12). A pod that keeps logging it, every 5 s (`wait_ms` 5000), reaches a replica through the address: fix where the Service or DNS name points (the failover itself). Restarting the game pods doesn't help, they reach the same address. |
| Redis hangs: a node lost its network, a rule drops packets, Redis is frozen (`replacing the redis connections` with `reason: timeout`, events answered `unavailable`) | Each pod replaces its connections within 2–4 s, then retries from 1 s up to every 30 s while Redis doesn't answer, unready meanwhile. Once Redis answers it's ready again within seconds: a replacement waiting its turn checks first, and keeps connections that work again. Find what drops the packets: Redis's pod and node (`kubectl -n <namespace> get pod -l app.kubernetes.io/name=redis -o wide`, the node's conditions), NetworkPolicies. A frozen Redis that doesn't come back: restart it (state-changing; it ends every game, as Redis down). |
| Every game pod draining or crash-looping | Check the rollout (`kubectl rollout status deploy/game`) and the logs for `invalid configuration` (the message lists each problem, minus values). |
| A room stuck with a lease held by a dead pod | Wait 15 s: the lease expires and another pod takes it. If it doesn't, check that some pod is ready. |
| Validator down | Fix the validator; nothing to do in the game. Each pod's circuit breaker sends answers to the vote without asking it, and closes by itself on the first good probe (ADR 0128). |
| A game played one round more than `MAX_ROUNDS` | Expected only while pods from before ADR 0121 and after it sweep rooms together (the first rollout of that change): an old pod starts a round from the last round's results pause. The extra round ends the game normally. Outside such a rollout it's a bug in the end check (`isGameOver` in `apps/game/src/engine.ts`). |
| The end screen's "משחק חוזר עם אותם שחקנים" (a new game with the same players) shows "unavailable" about 12 s after the tap | Pods from before ADR 0123 never answer `room:rematch` (only while that change rolls out). Otherwise Redis errors (`game_redis_errors_total`), or `busy`: five lost races in a row on one ended room | Wait for the rollout; Redis, as above. Players can still open a room and share its code. `game_rematches_total` shows rematches going through |
| In games with bots, the bots answer nothing (every bot line `empty`, round after round); `game_bot_word_lookups_total{outcome="failed"}` rising | The game can't get the bots' words: the validator is down or slow (over 1.5 s), or it predates `POST /v1/words` (404 in the warning `no words for the bots`). The game goes on; the bots sit those rounds out, with no strike | Fix the validator, or finish its rollout. Nothing to do in the game |
| "שחקו נגד בוטים" (play against bots) shows "unavailable" | Pods from before ADR 0127 never answer `quickplay:bots` (only while that change rolls out); otherwise Redis errors, as above | Wait for the rollout. `game_bot_games_total` shows bot games starting |
| A player who left a game in progress reloads and sees "אי אפשר לחזור לחדר" (can't get back to the room), or the others see them ranked last as יצא/ה (left) | Expected: leaving gives the seat up for good, its token dropped (ADR 0131). During a rollout, a pod from before that change keeps the token, so the reload gets back in | Nothing to fix. A player who left can open or join another game |
| `exec: "/bin/sh": ... no such file or directory` at container start, or `FailedPreStopHook` | Something runs a shell in an image that has none (ADR 0022): a shell-form command, an `exec` probe or a shell `preStop`. Use `httpGet` probes, and exec form for any command; for a command health check, `/nodejs/bin/node /app/dist/check-ready.js`. |
| `Cannot use import statement outside a module`, or `ERR_MODULE_NOT_FOUND` at start | The image is missing `package.json` (its `"type": "module"`) or a production dependency: an image not built from `apps/game/Dockerfile` as committed. Rebuild it. |
| Pods killed during rollouts without `server:draining` reaching players (no `"msg":"draining"` in the log before the pod went) | The server isn't PID 1 (a wrapper such as `npm start` or a shell is in between), or `terminationGracePeriodSeconds` is shorter than the drain (apps/game/README.md → Shutdown). |

Every command in Diagnose is read-only. To end one stuck game by hand, delete its keys and its timer together:

```bash
redis-cli DEL rb:room:<CODE> rb:room:<CODE>:t
redis-cli ZREM rb:deadlines <CODE>
```

That ends the game for its players, so it's state-changing: in a shared environment a human runs it or approves the exact command (CLAUDE.md → Rules, rule 2). Its answer and vote hashes expire by themselves.

## Verify

- `curl -s <pod>/readyz` returns `{"status":"ready"}`.
- `ZRANGEBYSCORE rb:deadlines -inf <now - 15 s>` is empty.
- A bot game finishes: the bots' synthetic game against the environment ([apps/bots](../../apps/bots/README.md); locally, `make smoke`).

## Roll back or escalate

- A bad game release: roll the image back. Room state is compatible as long as the room JSON only gains fields. A field the old code doesn't know is ignored, and one it expects but is missing would break it, so remove fields across two releases.
- Redis itself: escalate to whoever owns the data layer; the game can't run without it (ADR 0019).

## Prevention

- The alerts above (ADR 0100), rooms past their deadline included (`GameRoomsOverdue`, on `game_rooms_overdue`).
- The test arena kills game pods during play on every preview.
- Per-address limits on connections, seats and rooms, counted across the pods (ADR 0130), and `GameRedisMemoryHigh` well before Redis is full.
- Redis with `maxmemory-policy noeviction` and a `maxmemory` cap (ADR 0130), and the game warns when it isn't. Pods that notice a failover, a hung connection or a split themselves, and replace their connections (ADR 0163). Redis keeps nothing on disk (ADR 0163); a replica with automatic failover is a follow-up.
