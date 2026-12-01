# Game load: players per pod, and the autoscaling target

What a game pod costs per connected player, and how fast it acknowledges answers as players grow, to set the target KEDA keeps per pod (`autoscaling.targetPerPod` in `deploy/envs/<env>/game/values.yaml`, ADR 0101). This first round is local; the EKS round with KEDA scaling follows (below).

## Method (2026-12-01, local)

- **The stack:** `compose/compose.yaml` under its own project name, the images built from `a09d535` (the game as on `main`): nginx in front of two game containers, Redis, the validator and Postgres.
- **Each game container sized like its pod** (`deploy/apps/game/values.yaml`): a 256 MiB memory limit, Node's heap at 192 MB, and one CPU (Node runs on one core anyway). Its per-address cap raised, since every bot comes from one address.
- **The load:** `bots load` in four steps of 10, 40, 100 and 160 rooms, 6 players each, 2 games per room back to back (15-second rounds, 3 rounds), rooms started 50 ms apart. Every bot is a real client of the protocol, answering and voting each round.
- **The measurement:** every 10 seconds each pod's `/metrics`: `game_players_connected`, the CPU it used over the interval (`process_cpu_seconds_total`), its resident memory, and the p95 of `game_answer_ack_seconds` over the interval (the server side of the SLO). The bots report the client side. The raw samples: [`data/game-load-2026-12-01.csv`](data/game-load-2026-12-01.csv).
- **The machine:** a laptop (WSL, 8 CPUs) that also ran the bots, Postgres and another local Kubernetes cluster. Absolute numbers are this machine's; the shape is what carries over.

## Results

Per pod, over each step (samples while players were connected; an idle pod uses 0.02 cores):

| Step | Players per pod (peak) | CPU, cores (mean / max) | Memory, MiB (max) | Answers acknowledged | Server ack p95 per 10 s (median / max) | Client ack p95 / p99 (bots) | Failed games |
|---|---|---|---|---|---|---|---|
| 10 rooms | 30 | 0.057 / 0.107 | 111 | 323 | 4.9 / 22.0 ms | 19.8 / 37.7 ms | 0 of 20 |
| 40 rooms | 120 | 0.101 / 0.209 | 112 | 1,291 | 10.7 / 137.5 ms | 52.8 / 164.8 ms | 0 of 80 |
| 100 rooms | 304 | 0.220 / 0.517 | 116 | 3,240 | 20.6 / 107.5 ms | 63.8 / 145.7 ms | 0 of 200 |
| 160 rooms | 484 | 0.269 / 0.517 | 126 | 5,185 | 19.1 / 178.8 ms | 89.4 / 210.5 ms | 0 of 320 |

- **CPU grows with players, slower than linearly:** about 0.1 cores at 120 per pod, 0.27 at 480.
- **Memory hardly moves:** 111 to 126 MiB from 30 to 484 players per pod, half the 256 MiB limit.
- **Acknowledgement stays inside the SLO** (99% within 250 ms, ADR 0100) at every step: no 10-second p95 crossed 250 ms on the server, and the bots' p99 stayed under it too. No game failed, nobody reconnected.

## The target: 100 players per pod

The pod requests 0.1 CPU (`deploy/apps/game/values.yaml`), and the scheduler and Karpenter place pods by what they request. At about 120 players per pod a pod uses its request. So **KEDA keeps 100 players per pod**: each pod stays near the CPU it asked for, and nodes aren't packed on a promise the pods don't keep. Latency isn't what limits it: up to almost 5 times that, acknowledgement stayed inside the SLO.

It also bounds what one pod's loss costs: each pod that drains or dies sends its players, about 100, to reconnect elsewhere.

With 2 to 6 pods in prod, that's room for about 600 players before `KubeHpaMaxedOut`; on kind, 2 to 4 pods, about 400.

## KEDA on kind (2026-12-01)

The same game on kind, with KEDA scaling it (2 to 4 pods, 100 players per pod), under `bots load` with 80 rooms of 6 players (480 players), 3 games per room, recorded every 10 s:

| Time (UTC) | Players | HPA current → desired | Ready pods | Players per pod |
|---|---|---|---|---|
| 14:30:44 | 0 | 2 → 2 | 2 | 0, 0 |
| 14:30:56 | 240 | 2 → 2 | 2 | 0, 240 |
| 14:31:06 | 480 | 2 → 4 | 2 | 240, 240 |
| 14:31:18 | 480 | 2 → 4 | 4 | 240, 240 |
| 14:31:30 | 480 | 4 → 4 | 4 | 0, 0, 240, 240 |
| 14:36:15 | 480 | 4 → 4 | 4 | 120, 120, 120, 120 |

- **New capacity within about 35 s of the players:** KEDA asked for 4 pods (480 / 100 = 5, capped at 4) within one poll, and both new pods were ready 12 s later.
- **New pods take no player until they reconnect.** A WebSocket stays on the pod it opened on, so the players who caused the scale-up stayed on the two old pods (240 each) until their games ended. Each room's next game opened new connections, and the load evened out at 120 per pod about 5 minutes later, one game's length. Scaling serves the next players, not the current ones: the target has to leave room for a pod's players to grow until their games end.

## Next: on EKS

The same steps against prod through the ALB, with KEDA on: the replicas over time as the players ramp up, how long a new pod takes to be ready and take players, a rollout under load, and whether 100 per pod holds on `c7i-flex.large` nodes. That round needs `plat env up` (about $0.37 an hour, `docs/cost.md`).
