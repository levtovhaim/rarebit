# 0140. A synthetic canary in the cluster: the bots image as a long-running service, its games marked and kept out of the players' figures

- **Status:** accepted
- **Date:** 2026-12-09
- **Deciders:** platform owner

## Context

- The game's alerts (ADR 0100) watch its parts: pods not ready, Redis errors, slow acknowledgements, refused connections. None of them sees **a round that doesn't finish correctly**: a phase that stalls, scores that don't add up, a pod that loses its players on a drain. Today a player would report that first (issue #300).
- The bots already judge a whole game that way (ADR 0023): the synthetic run plays one private game and exits 0 or 1. It runs from `make smoke`, `make kind-smoke` and by hand, never on a schedule, and an exit code reaches no alert.
- Played through the ALB, the bots count against the per-address limits every pod shares (ADR 0130), as one more client address.
- Every answer a game scores goes to the answers stream, and from there into rarity; every round and room counts in the game's metrics and dashboards. A game played every few minutes, all day, would skew both. Quick-play bots (ADR 0127) already keep their answers out of the stream, with counters of their own.

## Decision

- **A `canary` mode in the bots** (`apps/bots`): one private game after another with 3 bots, a minute apart (`BOTS_INTERVAL`), until SIGTERM, each judged as the synthetic run judges it. It serves `/healthz`, `/readyz` (503 once stopping), `/metrics` and `/version`, and logs a JSON line per game. Its metrics, written by hand in Prometheus's text format: `canary_games_total{result}`, `canary_consecutive_failures`, `canary_last_success_timestamp_seconds` (its start until its first passed game), `canary_last_game_timestamp_seconds`, and histograms of a passed game's and round's duration. A game a stop cuts short isn't counted; a game that throws is a failure.
- **Every game ends, in a bounded time:** from connecting to the last bot seeing the end, it fails after `BOTS_TIMEOUT` (8 minutes for the canary), and a stop ends it at once, setup included. A connection the game opens but never lets in fails after 10 s, and one it closes before letting the bot in fails at once. An event a bot can't take (a malformed one from the game) fails its game; it never ends the process. A long-running process can't wait on a game forever, or lose its counts to a crash.
- **A service, `deploy/apps/canary`,** through the shared chart: the bots image (`rarebit/bots`, as `validator-migrate` runs the validator's), `args: [canary]`, one replica, 20m CPU and 64 Mi requested. It plays against the game's Service (`http://game:8080`), not the ALB: it tests the game, not the load balancer, and the game counts the pod's own address. Prod and kind run it; previews don't (their games are their pull request's checks and the arena's, and their alerts page nobody). Its origin is the one the game allows: the ConfigMap `game-origin` on prod, `http://127.0.0.1:8090` on kind.
- **Its games are marked:** the canary's connections send `{ synthetic: true }` in the Socket.IO handshake. A room such a connection creates is synthetic, and so is its rematch. The game then keeps it out of the players' figures: its answers never reach the answers stream (so never rarity), its rounds and rooms count only in `game_synthetic_rounds_total` and `game_synthetic_rooms_total`, the active-rooms gauge skips it, its answers stay out of `game_answer_ack_seconds` (the SLO) and get no "did you mean …?", and its `quickplay:join` is refused, so it never sits in a player's game. Everything else is the same code path: the limits, the filter, scoring, the vote, the sweepers. The product counters (ADR 0141) count its games started and ended under `canary="true"`, which the Product dashboard leaves out; its rounds, like `game_rounds_total`, aren't in them.
- **The mark needs no secret.** Any client may send it; it only takes that client's own games out of the figures and spares it the suggestion lookups. Nothing it unlocks is privileged.
- **Four alerts** (`deploy/platform/alerts/canary.yaml`, runbook `docs/runbooks/canary.md`):
  - `GameCanaryFailing` (page): 2 games in a row failed, in a canary that passed one in the last 3 hours, for a minute. Over 3 hours, not since the pod started: a deploy that changes the game and the bots restarts the canary with the very game it must judge;
  - `GameCanaryNoSuccess` (page): no passed game for 20 minutes, or none since the canary started 20 minutes ago, for 2 minutes;
  - `GameCanaryDown` (ticket): no successful scrape of the canary for 30 minutes;
  - `GameCanaryRestarting` (ticket): its container restarted twice in 30 minutes. Each restart resets the counts the two pages read.
- **Silent during a teardown:** each rule is `unless` Argo CD's application controller has 0 replicas, which is `env.sh down`'s first step, before it deletes the canary and the game. The nightly teardown pages nobody. Scaling the controller to 0 by hand mutes them too; without kube-state-metrics they fire as usual.

## Alternatives considered

| Option | Why not |
|---|---|
| A CronJob running the synthetic mode every few minutes | Its verdict is an exit code: reaching an alert needs a Pushgateway or kube-state-metrics' Job status, and a Job's pods and history to clean up. A long-running pod serves its own `/metrics` like every other service |
| Play through the ALB, as a player would | It counts against the per-address limits (ADR 0130), and an ALB problem is not the game's. The game's Ingress and its ALB stay `make kind-smoke`'s and the arena's to check |
| Mark the canary's games by nickname or room code | A player could pick the same name; a field in the handshake is one bit with one meaning |
| A secret for the mark | It only removes the sender's own games from the figures; a secret would be one more thing to rotate for no gain |
| Drop the canary's games out of the stream in the ingest worker | The rarity pipeline would have to know about the canary; the game already decides per room what reaches the stream (ADR 0127) |
| An Alertmanager inhibit rule while tearing down | An inhibit needs a source alert, and `deploy/test/alerts.sh` lets an alert have only the two routed severities; the condition in each rule is one line, tested offline |
| Fire on one failed game | One game can fail for a passing cause, such as the node under a game pod lost mid-round; two in a row is a pattern |

## Consequences

- **Good:**
  - a broken round pages within about two canary games (about 12 minutes at most) of the break, before a player has to report it;
  - it reuses the bots' verdict, which the integration tests already drill (a pod killed, a pod drained, every pod gone);
  - one small pod: 20m CPU and 64 Mi requested, on nodes Karpenter already runs (`docs/cost.md`).
- **Bad / risks:**
  - **`game_players_connected` counts its 3 connections** while a game runs: the KEDA metric reads 3 players more than there are, far under one pod's target of 100.
  - **A canary that restarts often never fires `GameCanaryNoSuccess`:** its start stands in for a success. `GameCanaryRestarting` reports it instead, as a ticket.
  - **Previews build the bots image** too: `ci/services.sh preview-images` lists the images the services in `deploy/apps` run, and the canary runs the bots' (kind's bootstrap and `deploy/push-images.sh` need it in that list). One more image build per preview pull request, and a pull request that changes only `apps/bots` now gets a preview, though a preview doesn't run the canary. A list of its own for what a preview runs would end both, at the price of changing kind's bootstrap and the image push.
  - **A new prod needs the canary's first pin:** `env.sh up` refuses a service without `deploy/envs/prod/<service>/image-tags.yaml`, which the first main build of the bots image after this change writes through its promotion.
  - **`env.sh up` restarts the canary with the game** when it changes the ConfigMap `game-origin` on a running cluster. A change made by hand restarts neither, and the canary's games then fail until it restarts (the runbook says so).
  - **A new environment whose database takes over 20 minutes** to become playable after the ConfigMap exists would fire `GameCanaryNoSuccess` during `env.sh up`.
- **Follow-ups:** fire each alert once on kind on purpose (the runbook's Prevention), and record the date.

## How we'll know it was right

A round broken in an environment (a game pod scaled to 0 under the canary on kind, or a real regression) pages within about two games, the nightly teardown pages nobody, and the players' figures (rounds, answers, rarity) show no game the canary played.
