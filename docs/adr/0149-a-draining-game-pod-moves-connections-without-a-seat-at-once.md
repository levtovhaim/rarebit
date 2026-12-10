# 0149. A draining game pod moves connections without a seat at once, and serves every request until they go

- **Status:** accepted; supersedes ADR 0020 in part (when a draining pod sends `server:draining`, and the `draining` error)
- **Date:** 2026-12-10
- **Deciders:** platform owner

## Context

- **A game pod drains in two steps** (ADR 0020, the game's README → Shutdown). On SIGTERM its readiness fails, so the load balancer stops sending it new connections, and it refuses new WebSocket handshakes. It keeps serving the connections it has for `DRAIN_DELAY_SECONDS` (15 s by default), then sends `server:draining`: clients reconnect to another pod and resume their seat from Redis.
- **During the delay it refused the requests that take a seat.** `room:create`, `room:join`, `quickplay:join`, `quickplay:bots`, `room:resume` and `room:rematch` were answered `draining`. A player on the home screen holds a connection but no seat; on every rollout, one whose connection was on the draining pod and who tapped "create" or "join" in those 15 s saw an error (#57). Nothing was lost, and a retry worked once the client had moved.
- **Nothing ties a connection without a seat to its pod.** All room state is in Redis (ADR 0019); such a connection can move at any moment without anything to resume.

## Decision

- **At the start of a drain, the pod sends `server:draining` to every connection that holds no seat** (`moveSeatless` in `apps/game/src/socket.ts`), and logs how many it moved (`moved_without_seat`). One with a request in flight is skipped, and moved right after that request's reply, so the client never misses a reply it is waiting for.
- **While draining, the pod serves every request**, the six above included. A request already sent when the move arrives (one network delay) gets its room: the player then resumes that room elsewhere with the players who were already seated.
- **A connection that ends up without a seat while the pod drains (it left its room) is moved after that reply.** Each connection is moved once.
- **Connections with a seat are moved when the delay ends, as before.** Moving them early would break no rule, but the delay is what lets the load balancer stop routing to the pod first, so their reconnects all land on pods that stay; a seated player sees the "switching server" banner once.
- **The `draining` error stays in the protocol** for clients talking to servers that predate this decision; a server that has it never sends it.

## Alternatives considered

- **Clients treat a `draining` reply as "reconnect, then retry the action once"** (the issue's other proposal). Rejected: it needs the same change in the web client, the bots and the fake game, keeps a refused request on every rollout, and a retry of `room:create` after a reply that was lost could make two rooms.
- **Serve every request and move everyone, seated or not, when the delay ends.** Rejected: a player who creates a room during the delay gets it on a pod that is going away, and 15 s later the new lobby shows the "switching server" banner. Moving first means the room is made on a pod that stays.
- **Keep refusing, and move a connection without a seat the moment it asks.** Rejected: the player still waits for a refused request and a reconnect before the action, instead of the reconnect happening while they read the home screen.

## Consequences

- **A rollout shows a lobby player no error.** A player on the home screen sees the "connecting" line for the reconnect's 0–2 s jitter, with its buttons off meanwhile; an action they tap waits for the new connection and is sent on it.
- **The early reconnects can reach the draining pod again** while the load balancer still sends it new connections (before it notices the failed readiness). The handshake is refused and the client retries after 1 s, 2 s, 4 s, each try likely to reach a pod that stays. Neither the web client nor the bots show this refusal as an error. Each one counts in `game_connections_refused_total{reason="not_ready"}` for a few seconds per pod; `GameConnectionsRefused` needs 10 minutes of refusals, so a rollout doesn't fire it.
- **The fake game used by the browser tests** (`tests/fake-game`) is one process with no other pod to move to; it still answers `draining` while it closes. The browser tests never close it mid-test.
- **The integration test** (`apps/game/test/game.integration.test.ts`, "drains: …") checks each part: connections without a seat hear `server:draining` within 1 s, a join during the drain is served, a leave gets its reply before the move, and a seated player hears it only when the delay ends.
