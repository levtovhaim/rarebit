# Runbook: the synthetic canary's games fail, or it can't be scraped, or it keeps restarting

- **Alert(s):** `GameCanaryFailing`, `GameCanaryNoSuccess`, `GameCanaryDown`, `GameCanaryRestarting` ([rules](../../deploy/platform/alerts/canary.yaml), ADR 0140)
- **Service:** [`catalog/canary.yaml`](../../catalog/canary.yaml); what it tests is [`catalog/game.yaml`](../../catalog/game.yaml).
- **Severity:** page (`GameCanaryFailing`, `GameCanaryNoSuccess`), ticket (`GameCanaryDown`, `GameCanaryRestarting`)
- **Last fired on purpose:** not yet live. Each alert fires and stays quiet in its unit test (`deploy/test/alerts/canary.test.yaml`); the first live drill is the first time it runs in an environment (Prevention).

## What it means

The canary is the bots image in its `canary` mode ([apps/bots/README.md](../../apps/bots/README.md) → Canary), one pod in namespace `rarebit` on the server, on kind and in prod (never in a preview). It plays one private game after another with 3 bots against the game's Service (`http://game:8080`, not Traefik or the ALB), a minute apart, and judges each game the way the synthetic run does: it ended, every bot saw the end, the scores add up, no phase sat more than 30 s past its deadline. A game, from connecting to the end, takes at most `BOTS_TIMEOUT` (8 minutes) before it counts as failed. Its `/metrics` keep the running total, and the alerts fire on it:

| Metric | Means |
|---|---|
| `canary_games_total{result="ok"\|"failed"}` | games played to a verdict (a game a stop cut short isn't counted) |
| `canary_consecutive_failures` | failed games in a row since the last that passed |
| `canary_last_success_timestamp_seconds` | when the last passed game ended (the canary's start, before its first) |
| `canary_last_game_timestamp_seconds` | when the last game ended, whatever its verdict |
| `canary_game_duration_seconds`, `canary_round_duration_seconds` | passed games, and their rounds, timed |

Its games are marked synthetic in the handshake, so the game keeps them out of the players' figures: not in `game_rounds_total`, `game_answers_total`, `game_rooms_created_total`, the active rooms, the acknowledgement SLO, or the answers stream (so not in rarity). They count in `game_synthetic_rooms_total` and `game_synthetic_rounds_total`. `game_players_connected` does count its 3 connections while a game runs.

None of the alerts fires while the environment is taken down: `env.sh down` scales Argo CD's application controller to 0 before it deletes anything, and every rule is silent while it's at 0. So is any other time the controller is at 0: scaling it down by hand during an incident mutes the canary too. Without kube-state-metrics (no controller count to read), the rules fire as usual.

### GameCanaryFailing

Two canary games in a row failed, in a canary that passed one in the last 3 hours (a canary restarted by a deploy counts its predecessor's). A player starting a game now probably meets what the canary met. It fires about a minute after the second failure: within about two games of the break (12 minutes for games that fail, 18 for games that hang until their timeout).

### GameCanaryNoSuccess

No canary game has passed for 20 minutes, about three games' worth, or none since the canary started 20 minutes ago. The games fail, hang until their 8-minute timeout, or never start: a new environment whose game never became playable, or a canary that can't connect.

### GameCanaryDown

Prometheus hasn't scraped the canary successfully for 30 minutes: the pod isn't running, its `/metrics` don't answer, or its ServiceMonitor is gone. Until it's back, the two alerts above can't fire. A ticket: the game itself may be fine.

### GameCanaryRestarting

The canary's container restarted twice or more in 30 minutes: out of memory, or a crash. Each restart resets its counts (failures in a row, the last success), so while it keeps restarting `GameCanaryFailing` and `GameCanaryNoSuccess` can't fire. A ticket: one restart (its node replaced) is normal, and the game itself may be fine.

## Impact on players

`GameCanaryFailing` and `GameCanaryNoSuccess`: players' games probably fail the way the canary's do (a round that stalls, a pod that loses its players, scores that don't add up), or nobody can start one. `GameCanaryDown` and `GameCanaryRestarting`: none by themselves; a broken game would be found by players instead.

## Diagnose (first 5 minutes)

1. Is the game itself down? Check the game's alerts first: `GameNotReady` and the others have their own [runbook](game.md).
2. Why the canary's games fail, from its log (one `game` line per game, `failure` says how):
   ```bash
   kubectl -n rarebit logs deploy/canary --since=30m | grep '"msg":"game"' | grep '"ok":false'
   ```
   The `failure` texts are the synthetic game's: [bots runbook](bots.md) → Diagnose has the table of what each means and where to look.
3. The canary's own figures:
   ```bash
   kubectl -n rarebit port-forward deploy/canary 8080:8080 &
   curl -s localhost:8080/metrics | grep -v '^#'
   ```
   In Grafana (Explore), `canary_consecutive_failures`, `time() - canary_last_success_timestamp_seconds` and `rate(canary_games_total[30m])`.
4. For `GameCanaryDown` and `GameCanaryRestarting`: the pod (its last state's reason: `OOMKilled`, or `Error` with the crash in `--previous`) and its target.
   ```bash
   kubectl -n rarebit get pods -l app.kubernetes.io/name=canary
   kubectl -n rarebit describe pod -l app.kubernetes.io/name=canary
   kubectl -n rarebit logs deploy/canary --previous
   kubectl -n rarebit get servicemonitor canary
   ```
   In Prometheus, Status → Targets: the `canary` job and its last error.

Signs it's the canary, not the game:

| Seen | Means | Fix |
|---|---|---|
| every game fails at once with `websocket error` | the game refuses the canary's origin: `BOTS_ORIGIN` (from the ConfigMap `game-origin` in prod; on the server, a value in `deploy/envs/ovh/canary/values.yaml`) isn't in the game's `ALLOWED_ORIGINS` (on the server, in `deploy/envs/ovh/game/values.yaml`). In prod, `env.sh up` restarts the game and the canary when it changes the ConfigMap; a change made by hand restarts neither | on the server, a pull request that makes the two values the same; in prod, restart the canary (below) |
| games fail with `not connected within 10000 ms` or `closed before connecting` | the game opened the connection but never let the bots in: its handshake waits on Redis (the per-address limits) | the game's [runbook](game.md) → Redis |
| no `game` line in its log for over 10 minutes | a game ends within 8 minutes whatever happens, so the canary is stuck | restart it (below), and open an issue with its log |
| `invalid options` in its log, the pod in CrashLoopBackOff | its settings are refused at startup (`BOTS_INTERVAL`, `BOTS_PORT`, `BOTS_URL`) | fix `deploy/apps/canary/values.yaml` by PR |
| `CreateContainerConfigError` | the ConfigMap `game-origin` doesn't exist yet (prod) | `env.sh up` writes it; see [eks.md](eks.md) |
| OOMKilled (`GameCanaryRestarting`) | the canary over its 128 Mi | its log's `game` lines and the PR that changed it |

## Fix

Fix what the game's or the bots' runbook says. The canary holds no state: restarting it is always safe, and a synthetic room it leaves behind expires on its own.

Restarting the canary (state-changing; anyone may run it in kind, prod needs a human's yes under CLAUDE.md rule 2):

```bash
kubectl -n rarebit rollout restart deploy/canary
```

## Verify

The next canary game passes: a `game` line with `"ok":true` in its log, `canary_consecutive_failures` back to 0, and the alert resolves (`GameCanaryNoSuccess` once a game passes, `GameCanaryDown` at the next scrape, `GameCanaryRestarting` 30 minutes after the last restart).

## Roll back or escalate

If a deploy broke the game, revert it by PR (the game's [runbook](game.md) → Roll back). If the canary itself is wrong (it fails games the players can play), silence its alerts rather than leave a page that cries wolf, and open an issue with its `game` lines. Scaling it down by hand doesn't hold: Argo CD puts a change made by hand back (selfHeal). A silence expires by itself ([alerts.md](alerts.md) → Silence an alert, with Alertmanager port-forwarded):

```bash
amtool --alertmanager.url=http://127.0.0.1:9093 silence add 'alertname=~GameCanary.*' --duration=4h --comment="<why, and the issue>"
```

## Prevention

- Fire each alert once on kind on purpose: scale the game to 0 under the canary (`GameCanaryFailing` after two failed games, `GameCanaryNoSuccess` after 20 minutes), delete the canary's ServiceMonitor (`GameCanaryDown` after 30 minutes), and stop its process twice, a few minutes apart (`GameCanaryRestarting`; the image has no shell, so Node sends the signal: `kubectl -n rarebit exec deploy/canary -- /nodejs/bin/node -e "process.kill(1, 'SIGTERM')"`). Record the date in **Last fired on purpose** above.
