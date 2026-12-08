# 0130. Per-address limits in Redis, and a Redis that refuses writes when full

- **Status:** accepted; adds to ADR 0019 (one more kind of key in the game's Redis) and to ADR 0020 (three error codes)
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **The game is public** on its own domain (ADR 0125), behind one ALB with no WAF. Anyone can open WebSockets and send `room:create`.
- **What limited a client so far** (`apps/game/README.md` → Limits): `MAX_CONNECTIONS_PER_IP` (20) open connections per address on each pod; 10 events in a burst, then 5 a second, per connection; a connection closed after 5 failed joins; 16 KiB frames. All of these are per connection or per pod, and all count open connections, not tries. A script that connects, opens a room, disconnects and starts again is held back by none of them.
- **Every room is state in Redis** (ADRs 0019, 0021): a JSON value and a few small hashes, kept `LOBBY_TTL_SECONDS` (600 s) after their last change. Rooms opened and left behind fill Redis for ten minutes each.
- **Any pod serves any client.** The ALB spreads one client's connections over 2–6 game pods (KEDA, ADR 0101), and pods restart in every rollout: a counter in a pod's memory would allow as much again on each pod and forget everything at each restart.
- **Redis is one replica** with a 256 Mi memory limit and no persistence (`deploy/apps/redis`). Prod already set `--maxmemory 160mb --maxmemory-policy noeviction`, with nothing that said so when it filled; the local stack's Redis had the policy but no cap.
- **The game's `/metrics` and probes** answer on the same port as Socket.IO (#56). The Ingress sends the game only `/socket.io`, which keeps them off the internet; nothing checked that it stays that way.

## Decision

**Three limits per client address, counted in Redis so every pod shares them, in fixed windows. Redis keeps `noeviction` with a cap, everywhere it runs, and an alert warns before it's full. `make deploy` keeps the game's Ingress to its Socket.IO path.**

- **The limits**, per address and per `RATE_LIMIT_WINDOW_SECONDS` (default 60), all checked at startup:

  | Setting | Default | Counts | Refused with |
  |---|---|---|---|
  | `RATE_LIMIT_CONNECTIONS` | 120 | Socket.IO handshakes, one per WebSocket | a failed connection, `too_many_attempts` |
  | `RATE_LIMIT_JOINS` | 30 | seats taken: `room:create`, `room:join`, `quickplay:join`, `room:rematch` | `too_many_joins` |
  | `RATE_LIMIT_ROOMS` | 10 | rooms opened: `room:create`, and `quickplay:bots`, which takes its room out of matchmaking so the next `quickplay:join` opens another (at most `RATE_LIMIT_JOINS`) | `too_many_rooms` |

  A refused request's reply carries `retryAfterSeconds`, the time left in its window. Not counted: `room:resume` (a drain or a rollout reconnects every player at once) and a room's own actions (answers and votes have the per-connection limit).
- **Sized for many real players behind one address:** a class, an office or a phone carrier's NAT. A game takes about five minutes, and a player takes one seat a game; 30 seats a minute is a room of 30 all joining at once, and 120 connection attempts a minute is each of them reconnecting through a rollout twice over. 10 rooms a minute is 10 groups starting private games in the same minute. With the defaults, one address opens at most 10 rooms a minute, private or bot games, where nothing held it before: at most 100 lobbies at any moment (each kept 10 minutes). Quick play otherwise fills a shared public room, and opens a new one only once that one is full or its game starts.
- **The address** is the `X-Forwarded-For` entry `TRUSTED_PROXY_HOPS` from the end, as the per-pod cap already reads it, without a port if the entry has one; an entry that isn't an IP address (a client's own header with too few proxies in front) counts as the peer's address instead. An IPv4-mapped IPv6 address counts as the IPv4 address. **An IPv6 address counts by its /64:** one home or phone gets a whole /64, and could take a new address in it for every try. Prod's ALB is IPv4 only today, so there every address counts on its own, a carrier's shared NAT address included. `make deploy` keeps the game at one trusted hop and the ALB writing `X-Forwarded-For` as it does (no `xff` load-balancer attribute): otherwise every player would count as a load balancer address.
- **One handshake per WebSocket:** a refused handshake closes its connection once the refusal is sent, and a second handshake on a connection that already had one is refused and closed. Our clients open a new WebSocket for every try; without this, a client could leave the namespace and replay the handshake on one open connection, each replay a Redis call that costs it nothing.
- **Counting:** one Lua script per try, `INCR` on `rb:limit:<limit>:<address>` for each limit the action counts against, and an expiry of one window on a key that has none. The first try starts the window; refused tries are counted too but never extend it. An address costs Redis one small key per limit, whatever its rate.
- **Fail open:** when Redis can't be asked, the try goes through, and `game_redis_errors_total` counts it. The limits exist to protect Redis; an action that needs Redis fails on its own when Redis does, and a refused player during a Redis blip would gain nothing. The per-pod cap and the per-connection limit don't depend on Redis and still hold.
- **The web UI** shows each refusal in Hebrew. A connection refused with `too_many_attempts` or `too_many_connections` keeps the reconnect loop going and shows why until it connects.
- **Kept low-cardinality:** no metric carries an address. `game_address_limited_total{limit}` counts refused tries per limit, `game_connections_refused_total` gains `reason="rate_limited"` (over the limit, or a second handshake), and `game_rooms_created_total{type}` counts rooms opened, which the limits are there to bound. The logs never name an address either. The counters' key names do, for at most a window, in Redis, which only the game's pods reach, with a password; anyone who can read them can read the game's state too.
- **Redis refuses writes when full, everywhere:** `maxmemory 160mb` (well under the 256 Mi container limit: fragmentation and client buffers need room) and `maxmemory-policy noeviction`, in the cluster (`deploy/apps/redis`, so prod, kind and every preview) and in the local stack. `make deploy` fails if the policy changes or the cap passes 70 % of the container's memory limit, and if prod's game overrides a per-address limit.
- **Alerts:** the game reads Redis's `used_memory` and `maxmemory` at each scrape (`game_redis_memory_used_bytes`, `game_redis_memory_max_bytes`). `GameRedisMemoryHigh` warns at 70 % for 5 minutes. `GameAddressLimited` warns when seats or rooms are refused at more than 3 a minute for 10 minutes; refused connections are `GameConnectionsRefused`'s, with their reason.
- **The game's runtime endpoints stay private (#56):** the game answers `/healthz`, `/readyz`, `/metrics` and `/version` at those exact paths only, and the Ingress gives it only a `Prefix` on its `SOCKET_PATH`, under which everything is Socket.IO's. `make deploy` checks every environment's Ingresses and the preview's: the game's one path is that `Prefix`, and no Ingress has an annotation that forwards a path elsewhere or rewrites it (an ALB action, condition or transform; a Traefik middleware). The integration tests ask for each endpoint under `SOCKET_PATH`, with `..` and its encoded form, and get Socket.IO's 400.

## Alternatives considered

| Option | Why not |
|---|---|
| Counters in each pod's memory | The ALB spreads a client over every pod, so a limit of N allows N times the pods, and each rollout resets it |
| A sliding window (a sorted set of try times per address) | One entry per try: an address that floods costs Redis memory in proportion to its rate, the very thing to bound. A fixed window can let up to twice a limit through across a window's edge, which these limits can live with |
| Fail closed (refuse when Redis can't be asked) | A Redis blip would turn away every player, while the game's own readiness already stops new connections when Redis is down |
| An eviction policy (`allkeys-lru`, `volatile-lru`, `volatile-ttl`) | Redis would drop the key of a game in progress, or a deadline entry, with no error: a game would end or stall for its players while everything looked healthy. Every game key has a TTL too, so no `volatile-*` policy can single out the rate-limit counters |
| A second Redis, with eviction, for the counters only | Another pod, Secret and connection pool to run, for keys that are already small and short-lived |
| A WAF rate-based rule on the ALB | Counts HTTP requests, not rooms or seats (one WebSocket carries many); a monthly cost per web ACL and rule; and the local stack, kind and previews would have none. It can come later, in front of these limits |
| A readiness check that treats a full Redis as reachable | The pods would stay ready and take players into games that can't move; refusing them and paging (`GameNotReady`) is the honest signal |
| A separate port for `/metrics` and the probes | The cleanest separation, but a chart, NetworkPolicy and ServiceMonitor change for every service, while the exact-path routing and the Ingress check already keep them private |

## Consequences

- **Good:**
  - a script opening rooms or seats from one address is stopped at the same count whichever pod it reaches, and the most it can leave in Redis is bounded;
  - players behind one shared address play as before, up to a few dozen at a time;
  - a full Redis is loud: it refuses writes, the game says `unavailable`, the pods fail readiness (`GameNotReady` pages), and no game is lost without a word.
- **Bad / risks:**
  - one extra Redis round trip for each connection and each counted action (a few milliseconds at most);
  - many players behind one address, past the defaults, get refused: an event where a whole venue plays at once needs higher limits (they're settings, no image change);
  - an attacker with many addresses (a botnet, many IPv6 /64s) is limited per address only; the cap on Redis and its alert are the backstop, and a WAF the next step;
  - a full Redis is an outage of the whole game: every pod fails readiness, so the load balancer stops sending it players. Memory comes back as keys expire, lobbies within `LOBBY_TTL_SECONDS` (10 minutes) and counters within a window, but games in progress can't move, so theirs keep `ROOM_TTL_SECONDS` (2 hours). Sooner takes a person: raising `maxmemory` for the moment (`CONFIG SET`, within the container's limit) or ending games by hand, both state-changing (the game runbook). Prod already ran with this cap before this decision; the limits make filling it harder;
  - the local stack, kind and previews raise all three limits to 10,000, since their players, browser tests and bots share one address: the counting still runs there, but the defaults are only exercised by the integration tests.
- **Follow-ups:** a WAF rate-based rule if address-spread abuse shows up; Redis failover and persistence stay #30 and #31.

## How we'll know it was right

The integration tests run two game pods on one Redis: an address past each limit is refused on both pods, with `retryAfterSeconds`, and admitted again after the window; two addresses behind a proxy, and two IPv6 addresses in one /64, are counted as the header says; a replayed handshake on one WebSocket is refused and closed before Redis is asked. In prod, `game_address_limited_total` stays at 0 for real players, `GameAddressLimited` stays quiet, and `game_redis_memory_used_bytes` stays far under the cap.
