# 0106. An autoscaled WebSocket service rolls out every new pod at once (maxSurge 100%)

- **Status:** accepted
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **A game pod that stops drains:** its readiness fails, then after 15 s it tells its players to reconnect, and they resume on another pod from Redis (ADR 0020). Each reconnect is a pause in the player's game.
- **A rollout replaces the pods `maxSurge` at a time** (`maxUnavailable: 0`, so the old pods go only once new ones are ready). The game had `maxSurge: 2`, chosen when it ran a fixed 2 pods: both new pods at once, one reconnect per player.
- **Since ADR 0101, KEDA runs the game at 2 to 4 pods on kind and 2 to 6 in prod.** With 4 or 6 pods and a surge of 2, a rollout goes in waves; a player drained in the first wave can land on an old pod that drains in a later one, and reconnect again.
- **A count can't follow the autoscaler:** the chart renders before anyone knows how many pods KEDA will have started; Kubernetes takes a percentage of the pods there are at rollout time.
- **Measured on kind** (`docs/benchmarks/game-load.md`, 2026-12-02), a rolling restart at 4 pods under 480 players: when a new pod is ready within the 15 s drain delay (kind, an image on the node), the waves overlap and every player moves once, whatever the surge. When new pods are slow (`minReadySeconds: 30`, standing in for a pod that waits for a new node), a surge of 2 moved **87 of 480 players (18%) twice**. On EKS a new pod can wait about 30 s for a Karpenter node.

## Decision

- **The chart's `rollout.maxSurge` takes a count (1 to 20) or a percentage (`"1%"` to `"100%"`)**; the template writes a percentage as a string.
- **The game uses `maxSurge: "100%"`** (`deploy/apps/game/values.yaml`, every environment): a rollout starts as many new pods as there are, waits until they are ready, then drains the old ones together. Every drained player lands on a new pod.
- **`make deploy` requires it of every autoscaled service with WebSockets** (a ScaledObject, and an Ingress for `/socket.io`), with `maxUnavailable: 0`, and fails if it finds no such service (an Ingress path renamed would skip the check silently).
- The bots report each player's reconnects per game (`reconnects_by_bot`) and a run's players by their count of reconnects (`players_by_reconnects`): the measure for this decision and for later rollouts.

## Alternatives considered

| Option | Why not |
|---|---|
| A larger count (`maxSurge: 6`) | Right only while KEDA's maximum stays 6; a count that outgrows the pods is capped anyway, and the next change of `maxReplicas` would bring the waves back without a word |
| Keep the waves, and have a drained player avoid old pods | The client can't tell old from new pods: they sit behind one Service (and in prod one ALB target group) |
| `minReadySeconds` so a wave waits longer | Makes each wave slower, doesn't stop a drained player landing on an old pod |

## Consequences

- **Good:**
  - Each player reconnects once per rollout, whatever KEDA has scaled the game to.
  - The rollout is one step: as long as the slowest new pod takes to be ready.
- **Bad / risks:**
  - **A rollout doubles the game's pods for a moment** (6 → 12 in prod at the maximum): 0.6 CPU and 768 MiB more in requests at 6, inside the NodePool's 8 CPUs (`deploy/platform/karpenter-nodes`). Karpenter may start a node for them, and the rollout waits for it. When the NodePool is already full (a load test), the new pods wait for room and the old ones keep serving meanwhile (`maxUnavailable: 0`). Previews run a fixed 2, so their quota isn't touched.
  - Every old pod drains at the same time: their players all reconnect within the same 2 s window (the clients' jitter) onto the new pods.
- **Follow-ups:** none.

## How we'll know it was right

- Measured on kind with slow pods: 480 of 480 players moved once with `"100%"`, against 87 twice with a surge of 2; with fast pods, once either way. If a later run shows the old pods draining together hurting the players more than a second reconnect does (both `"100%"` runs had a higher answer ack p95, 73 to 145 ms against 29 to 90, on a machine shared with other builds), a surge between the two is the next option.
