# 0163. The game replaces its Redis connections after a failover or a hang, and Redis keeps nothing on disk

- **Status:** accepted; settles three of ADR 0019's follow-ups (the client's behavior on failover, a connection that hangs, the eviction policy) and its persistence question; a replica stays a follow-up
- **Date:** 2026-12-12
- **Deciders:** platform owner

## Context

- **Each game pod holds three Redis connections** (ADR 0019): commands, and the Socket.IO adapter's subscriber and publisher. node-redis (6.3.1) reconnects a connection whose socket errors or closes. Two failures leave the socket open, and nothing noticed them.
- **A failover keeps the old primary's connections open.** Measured with two Redis 8.10.3 containers: after `REPLICAOF` makes the old primary a replica, its clients stay connected. Their writes fail with `READONLY You can't write against a read only replica.` (a script's with `READONLY ... script: <sha>`), their reads succeed with that replica's data, and their `PUBLISH` succeeds but reaches only that server's subscribers. A pod whose publisher ends up on one server and its subscriber on the other stops hearing the other pods, with no error at all.
- **A connection that hangs is never noticed.** Packets dropped on the way without a reset (a node that lost its network, a firewall rule that drops, a frozen Redis): measured with a TCP proxy that keeps both sockets open and drops every byte.
  - With the settings so far (`pingInterval` 10 s, the default command timeout), in 50 s no command failed and no connection reconnected: every command waited for good, and the pod's Socket.IO events never got a reply.
  - node-redis's command timeout covers only the wait before the command is written; once written, a command waits for its reply forever. With a 1 s timeout and a 2 s ping, 0 of the commands failed in 15 s.
  - Its ping timer starts the next ping only after the last one settles, so the first ping that hangs stops them all.
  - `socketTimeout` (Node's idle timeout, 3 s) caught the idle subscriber after 4.7 s, and its every reconnect hung again; it never caught the command connection, whose writes count as activity.
  - The kernel gives up on unacknowledged data only after its retransmission limit (`tcp_retries2` = 15, about 15 minutes: documented, not measured), and Node has no `TCP_USER_TIMEOUT`.
- **What that costs players:** the web client waits 6 s for a reply, then sends the event again, up to twice; the bots wait 5 s. Readiness fails within 1 s (its write has its own deadline), so the load balancer stops sending new players, but the players already on the pod stay on a pod that can't serve them.
- **Eviction:** Redis must never evict a game's key (ADR 0130). Prod, kind, the previews (`deploy/apps/redis`, checked by `make deploy`) and the local stack (`compose/compose.yaml`) all run `maxmemory-policy noeviction`. The game itself didn't say anything when it ran against a Redis that evicts.
- **Persistence:** Redis runs as one pod with nothing on disk (`--save ""`, `--appendonly no`, an `emptyDir`). A Redis restart ends every game in progress (players get `not_found` on resume) and loses the answer events the pipeline hasn't read from `rb:answers`. Here Redis restarts when its pod is replaced: a rollout (Recreate), its node replaced or consolidated by Karpenter, and the nightly teardown, which ends everything anyway. A game lasts minutes (by default 10 rounds of 20 s, with a vote after each).

## Decision

**One supervisor holds the three connections (`apps/game/src/redis.ts`). A command gets a 1 s deadline, a probe checks the three every second, and a refused write or a failed probe replaces all three at once. At each connection, the game checks the eviction policy and warns. Redis keeps nothing on disk.**

- **A deadline on every command.** Each call on the command connection that hasn't answered within 1 s fails with `RedisTimeoutError`. The event's reply says `unavailable`, and the clients resend. A late reply is dropped. Only time in which Redis could have answered counts, so a stall of the process itself (a garbage collection, a burst) doesn't fail a command Redis answers in time:
  - node-redis writes a command in an immediate (`setImmediate`) that its call schedules, so a stall right after the call holds the write too. The deadline starts in an immediate scheduled after the call, that is after the write.
  - Timers run before I/O, so after a stall a timer can run before a reply already waiting in the socket is read. The timeout looks once more after I/O (another immediate) before it counts. That covers a path outside the process (the network, a Service); a hop inside the game's own process, like the failover tests' TCP proxy, costs a loop turn each way, and a stalled loop makes each turn as long as the stall.
- **A command that Redis ran after its deadline still took effect.** Most of what the game writes is safe to repeat or atomic: an answer's or a vote's write replaces the player's own (`HSET`), a room's compare-and-set and its answer events go together, and advancing a room checks its deadline and state first. The rest costs little: a claim on a due room that timed out gives its lease back at once (else the room would wait for the 15 s lease); a room created after its deadline stays an empty lobby until it expires; an answer resent after its first write counted, and after the round ended, gets `too_late`.
- **A refused write replaces the connections.** A `READONLY` reply to any command (readiness's write included) replaces the three.
- **A probe every second**, each step within 1 s:
  1. `SET rb:ready:<pod> 1 PX 5000` on the command connection (a replica refuses it: `readonly`);
  2. `PUBLISH rb:probe:<pod> <n>` on the publisher (0 receivers: the publisher and the subscriber are on different servers, `split`);
  3. the same message on this pod's subscriber, subscribed to that channel.

  No answer within 1 s is a `timeout`, and two probes in a row that time out replace the connections: one slow moment of Redis (a slow command holds every client) shouldn't make every pod reconnect at once. A connection whose TCP connection is up and whose handshake hasn't finished within 3 s is a `timeout` at once. A connection that isn't ready and has no TCP connection is reconnecting by itself (node-redis's backoff, up to 2 s), so the probe leaves it alone.
- **Replacing** closes the three client objects (`destroy()`, which fails the commands still waiting on them) and connects them again (`connect()`). The same objects: the store, the rate limits and the adapter keep their references, and the adapter keeps its rooms. node-redis resubscribes the adapter's channels and the probe's, and resolves the address again, so after a failover a Service leads to the new primary.
  - A connection that was ready is opened again at once.
  - One that wasn't may be inside node-redis's own connect loop, which checks whether its client is still open only after each wait (its TCP connection, its handshake, its pause between tries). Opened again at once, that loop carries on beside the new one: two sockets feeding one client, so every message on a subscriber arrives twice (found in review, reproduced). Such a connection stays closed for 2.5 s, longer than any of that loop's waits (2 s each), is closed once more (a socket the loop got meanwhile), then opened again 100 ms later.
  - A replacement that waited its turn checks the connections once more first, and keeps them if they answer again (a Redis that hung and came back, handshakes that finished meanwhile). A refused write always replaces them.
- **No loop.** The first replacement happens at once. Another within 60 s of the last waits 1 s, doubling up to 30 s for a timeout or a split, up to 5 s after a refused write: a replica answers at once, so trying costs three quick handshakes, and the address may move to the new primary any moment. Readiness fails from the moment a replacement is decided until the new connections are ready; liveness doesn't, so nothing restarts. The sweep stops meanwhile too, except for a split (the command connection is fine then).
- **The values:**
  - **1 s per command:** a Redis command here answers in milliseconds (with 600 players on EKS, answer acknowledgement p95 stayed at about 4.8 ms: `docs/benchmarks/game-load.md`). An event makes up to three Redis calls one after another, so a hung connection replies within about 3 s, before the bots' 5 s and the web client's 6 s give up. It's also readiness's own deadline.
  - **A probe every second, two timeouts to replace:** a hung connection is replaced 2–4 s after it hangs. It costs each pod one `SET`, one `PUBLISH` and one message a second.
  - **3 s for a handshake:** the TCP connection has its own 2 s (`connectTimeout`), and the handshake (`AUTH`, `CLIENT SETNAME`) takes milliseconds.
  - **1 s doubling to 30 s (5 s after a refused write), reset after a calm minute.** Pods see a failover in the same second and retry in step: at most three connections a pod each time, nothing for Redis.
- **`game_redis_reconnects_total{reason}`** counts each replacement, by `readonly`, `split` or `timeout`. A probe that fails for another reason counts in `game_redis_errors_total`.
- **No `pingInterval`:** the probe replaces it.
- **Eviction:** at each connection of the command connection, the game reads `CONFIG GET maxmemory-policy`. Anything but `noeviction`, or no answer (a managed Redis may refuse `CONFIG`), logs a warning, once per finding. Never a failure: the check can't tell a refused `CONFIG` from a wrong policy.
- **Persistence: none.** Redis keeps its `--save ""` and `--appendonly no`. The options and their costs:

| Option | What it would save | Cost |
|---|---|---|
| None (kept) | Nothing: a Redis restart ends the games in progress | None |
| RDB snapshots | A restart on the same disk rewinds rooms by up to the snapshot interval | Rewound rooms break the acknowledgement rule (ADR 0019): an acknowledged answer can be gone. A fork per snapshot doubles pages that change meanwhile, in a 256 Mi container with `maxmemory 160mb` |
| AOF, `appendfsync everysec` | A restart on the same disk loses at most 1–2 s | An fsync a second; a fork per rewrite, as above; the file outgrows the 64 Mi `emptyDir` (a rewrite starts at 64 MB by default) |
| Either, on a persistent volume | Survives the pod moving to another node, in the same zone | A gp3 volume (about $0.10 per GB-month in eu-central-1), and an EBS volume stays in its zone: a node lost with its zone keeps Redis down. Attaching it elsewhere takes a minute, and a force-detach up to 6 minutes, by when the games of that moment are over anyway |

A disk on the same pod saves nothing here: Redis's pod is replaced, not restarted in place, so an `emptyDir` goes with it. A persistent volume would bring back the rooms, but only after their players gave up. What would keep games running is a replica that takes over, and that is the follow-up.

## Alternatives considered

| Alternative | Why not |
|---|---|
| node-redis's `pingInterval` alone (as before) | Measured: it stops at the first ping that hangs. |
| `socketTimeout` | Measured: it catches only an idle connection, never the busy command connection; and each reconnect into a connection that still hangs times out again. |
| TCP keepalive | The kernel sends keepalive probes only on a connection with nothing in flight; a hung command has data in flight, so only the retransmission limit (about 15 minutes) applies. Node can't set `TCP_USER_TIMEOUT`. |
| Make liveness fail with Redis, so Kubernetes restarts the pod | A Redis outage would restart every game pod in a loop, ending every connection, to come back to the same Redis. Liveness stays on the process itself. |
| New client objects on each failover | The store, the limits and the adapter hold the old ones; the adapter's rooms live with its subscriber. `destroy()` then `connect()` on the same objects keeps all of it, once node-redis's own connect loop has stopped. |
| A Sentinel-aware client now | No Sentinel runs anywhere yet. With one, node-redis's Sentinel client would find the new primary itself; this supervisor still covers the hang and a split. |
| Fail the pod's start when the eviction policy isn't `noeviction` | A managed Redis may refuse `CONFIG GET`: the game would refuse to start on a correct Redis. |

## Consequences

- **A failover with a Service that moves to the new primary costs the players nothing visible:** the integration test (`apps/game/test/redis-failover.integration.test.ts`) promotes the replica mid-round. Both pods replace their connections at their first refused write (`game_redis_reconnects_total{reason="readonly"}`), are ready again, all six game connections end up on the new primary and none on the old one, and the game finishes with the right scores. An answer sent at that moment may get `unavailable` once; the client resends it.
- **A hung connection costs an event one second, and the pod a few:** in the test, an event got its reply after 1,001 ms (before, it never would have), and the connections were replaced after 3,114 ms (two probes). With Redis hanging for 5 s, new connections included, both pods were ready again 5.3 s after it answered (the replacement waiting its turn, then the 2.5 s a connection node-redis was still connecting waits), and the game finished.
- **A frozen Redis that thaws leaves no extra connection:** the test pauses every client for 10 s (`CLIENT PAUSE ALL`), so the pods replace their connections, then again while node-redis is still connecting them. After the thaw, the primary has exactly the six game connections, none unnamed, and the next round's start reaches each player once. Opened again without waiting out node-redis's connect loop, the same test found twelve.
- **Stalls of the process don't fail commands or replace connections:** the test blocks a pod's event loop for 1.2 s nine times in a row, in a timer, an I/O callback and an immediate in turn: no command fails (`game_redis_errors_total` stays put) and the connections stay. It passed 6 of 6 runs with 4 busy loops on 8 CPUs, on top of a load average of 18 to 48 from other work. Its pod connects to Redis directly. An earlier version went through the tests' TCP proxy, which runs in the pod's process: each round trip took three loop turns of 1.2 s, and the probe timed out (once in CI, and in 1 of 3 runs with every CPU busy). Each guard has a unit test that fails without it: a stall between a command's call and its write (with the deadline from the call, the earlier test replaced the connections in 3 of 3 runs with every CPU busy), and a reply that arrived during a stall and waits in the socket.
- **A split is replaced too:** the test sends the publisher to one server and the subscriber to another; the pod notices within a probe and ends up with all three on one.
- **Nothing makes a failover in our clusters yet.** Redis is one pod; the supervisor is ready for the day one does. Until then, a Redis restart ends every game, as before.
- **Follow-up:** a Redis replica with automatic failover (Sentinel, or an operator) behind the same Service, so losing the Redis pod doesn't end games. With it, the primary must not restart empty and be followed by its replicas (which would wipe them): either persistence on the primary, or a restart that waits to be made a replica. That decision, and its cost (a second Redis pod, and maybe a volume), belong to that change.
