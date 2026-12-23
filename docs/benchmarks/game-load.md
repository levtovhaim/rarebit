# Game load: players per pod, and the autoscaling target

What a game pod costs per connected player, and how fast it acknowledges answers as players grow, to set the target KEDA keeps per pod (`autoscaling.targetPerPod` in `deploy/envs/<env>/game/values.yaml`, ADR 0101). This first round is local; the EKS round with KEDA scaling and a run on the server players use, which has no KEDA, follow (below).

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
- **Down slowly, as set:** the last players left at about 14:45:20; the HPA asked for 3 pods at 14:49:42, when the 5-minute stabilization window had passed since its last high reading, and for 2 at 14:51:27, one pod per 2 minutes. Each pod removed drained first.
- **New pods take no player until they reconnect.** A WebSocket stays on the pod it opened on, so the players who caused the scale-up stayed on the two old pods (240 each) until their games ended. Each room's next game opened new connections, and the load evened out at 120 per pod about 5 minutes later, one game's length. Scaling serves the next players, not the current ones: the target has to leave room for a pod's players to grow until their games end.

## On EKS (2026-12-01)

Prod, brought up from main (`plat env up`), with the game at `main-38632e0`: KEDA 2 to 6 pods, 100 players per pod, on Karpenter's on-demand `c7i-flex.large` nodes (no spot, as on every up so far).

**Through the ALB,** from a laptop: 15 bots, 3 games, all finished, none failed; answer acknowledgement p95 81.6 ms and room join p95 75 ms, most of it the round trip to Frankfurt. A laptop can't go further through the ALB: every bot shares its address, and the game takes 20 connections per address per pod (`MAX_CONNECTIONS_PER_IP`), so about 120 players at most, short of what scales the game.

**Inside the cluster,** for scale: a Job of 30 bots pods, 20 players each (600), straight to the game's Service, each pod with its own address. From the Kubernetes events:

| Time (UTC) | What |
|---|---|
| 15:38:34 | the Job starts; some of its pods wait for room |
| 15:39:04 | Karpenter's first new node registers (about 30 s after the pods were pending) |
| 15:39:09 | the HPA asks for 4 game pods (the players above 100 per pod) |
| 15:39:39 | 4 game pods ready (30 s, an image pull on a new node included); the HPA asks for 6 |
| 15:40:04 | 6 game pods ready, on a node registered at 15:39:29; 5 nodes in all |

- **600 players to 6 ready pods in 90 s**, with 3 new nodes. Answer acknowledgement p95 stayed at about 4.8 ms throughout, against the SLO's 250 ms.
- **Players moved to the new pods at their next game**, as on kind: 287 and 313 on the first two pods until the first games ended (15:43), then 92 to 123 on each of the 6.

**A rolling restart under that load** (`kubectl rollout restart deployment/game` at 15:45:04): the rollout was done 25 s later (two new pods at a time), and the players were back on 6 pods, 75 to 118 each, 76 s after the restart. The game logged no warnings or errors, refused no connections, and had no Redis errors; acknowledgement p95 stayed at about 4.8 ms.

**What this run doesn't show:** at 15:51 one bots pod finished with more than 2 failed games, and because the Job had `backoffLimit: 0`, the Job failed and took the other 29 down before they wrote their summaries, so the bots' failure reasons and their reconnect counts per player are lost. The game's side saw no error. The next run uses an Indexed Job with a backoff limit per index, and keeps the bots' logs. How many times a player reconnects in one rollout at 6 pods (with `maxSurge: 2`, a drained player can land on an old pod and be drained again) is still to measure.

**Also seen:** on a new environment the game runs at one pod for about 7 minutes (15:25:38 to 15:32:30), until KEDA's HPA exists and raises it to its minimum of 2: the chart leaves `replicas` out as soon as autoscaling is on, before KEDA serves its kind (docs/runbooks/autoscaling.md).

## On the server (2026-12-23)

The one rented server (ADRs 0187, 0188), with the game at a fixed two pods and every other service and add-on running. The bots played against the public address, over HTTPS, from a home connection about 80 ms away.

**36 bots in 12 games at once** (22:02 to 22:09 UTC): all 12 games finished, with no reconnects.

- **At the player,** answers were acknowledged in 74 ms at p50, 85 ms at p95 and 92 ms at p99. A smaller run earlier that day, three bots over ten rounds, had 81 ms at p95.
- **On the server itself** the acknowledgements took under 5 ms at p99, and all were within the SLO's 250 ms: what the player waits for is the network.
- **The machine had room:** all pods together used about 0.3 of the 4 cores, 4.6 GB of memory was in use and 3.1 GB available.

**What this doesn't show:** the most players the server can carry. Every bot of one machine shares its address, and the game takes 20 connections per address per pod (`MAX_CONNECTIONS_PER_IP`).

## Rolling restarts under KEDA, on kind (2026-12-02)

How many times a player reconnects in one rolling restart of the game at 4 pods, with `maxSurge: 2` (main) and with `maxSurge: "100%"` (ADR 0106). The question from the EKS run above, which lost its counts.

**Method.**
- kind (3 nodes, Kubernetes 1.37), the game's code as on `main` (this change touches only its chart values), KEDA scaling it 2 to 4 at 100 players per pod.
- The load: an Indexed Job of 10 bots pods, each `load --rooms 8 --players 6 --games 2` (480 players), straight to the game's Service, the bots image built with the per-player counts (`reconnects_by_bot`). `backoffLimitPerIndex: 0` and `maxFailedIndexes: 10`, so a pod whose games fail ends alone and the others keep playing; each pod's log streamed to its own file from its start.
  ```yaml
  spec:
    completionMode: Indexed
    completions: 10
    parallelism: 10
    backoffLimitPerIndex: 0
    maxFailedIndexes: 10
  ```
- The restart: once every room's first game had ended and a minute had passed (the players had reconnected for their second game and spread over the 4 pods KEDA had started), `kubectl rollout restart deployment/game`.
- The count: the games running at the restart (started before it, ended after it), each player's reconnects in that game.
- Two speeds of new pod: as kind starts them (ready in a few seconds), and with `minReadySeconds: 30` set on the Deployment for the run, standing in for a new pod that waits for a node (Karpenter took about 30 s for one in the EKS run above).

**Results** (each run: 160 games, all finished, none failed; every reconnect was a `server:draining`):

| Run | Players per pod at the restart | Rollout | Players reconnected once | Twice | Reconnect p95 per bots pod | Answer ack p95 per bots pod |
|---|---|---|---|---|---|---|
| `maxSurge: 2`, fast pods | 114–134 | 23 s, in 3 steps | 480 | 0 | 2.8–3.6 s | 43–90 ms |
| `maxSurge: 2`, slow pods | 109–127 | 78 s | 393 | **87 (18.1%)** | 2.1–2.6 s | 29–71 ms |
| `maxSurge: "100%"`, slow pods | 103–131 | 63 s | 480 | 0 | 2.3–2.6 s | 73–143 ms |
| `maxSurge: "100%"`, fast pods | 103–127 | 23 s | 480 | 0 | 5.9–6.5 s | 81–145 ms |

- **With fast pods, the waves overlap:** a new pod is ready within a few seconds, before the 15 s drain delay of the first old pods ends, so when their players are told to move, the other old pods are already unready and out of the Service. Nobody lands on an old pod, whatever the surge.
- **With slow pods, a surge of 2 drains 18% of the players twice:** the first old pods' players move while the second wave's new pods aren't available yet, so the old pods still serve, and about a third of the moving players (87 of the roughly 240 on the first two pods) land on one and are drained again. A surge of 100% starts every new pod first, and every player moved once.
- **Latency:** in the two runs with `"100%"`, the answer ack p95 per bots pod was higher (73 to 145 ms against 29 to 90), still far inside the SLO's 250 ms; the fast-pod run's reconnects also took longer (p95 about 6 s against 2 to 4). All old pods drain together then, so their players reconnect in the same 2 s window; but the slow-pod run with `"100%"` drained them together too and reconnected as fast as the others, and the machine ran other builds during both, so these four runs don't settle the cause; a repeat of the fast-pod pair on EKS would.
