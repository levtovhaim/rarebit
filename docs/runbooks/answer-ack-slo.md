# Runbook: the answer acknowledgement SLO burns its budget

- **Alert(s):** [`GameAnswerAckBudgetBurn`](#gameanswerackbudgetburn), from [`deploy/platform/alerts/answer-ack-slo.yaml`](../../deploy/platform/alerts/answer-ack-slo.yaml)
- **Service:** [`catalog/game.yaml`](../../catalog/game.yaml)
- **Severity:** page (`critical`, a fast burn) or ticket (`warning`, a slow one): the same alert name at two severities
- **Last fired on purpose:** 2026-12-01, on kind, both severities: Redis paused writes 400 ms out of every 500 ms for 15 minutes under a `bots load` run. The page fired 2 minutes after its 1 h and 5 m windows crossed 14.4, the ticket 15 minutes after its windows crossed 3; the page kept firing until its 30 m window cleared, as designed. That run held thousands of answers an hour, far above the floor added since (300, ADR 0113), which the unit tests cover

## What it means

The SLO (ADR 0100): **99% of answers are acknowledged within 250 ms**, over 30 days. So the error budget is 1% of answers: in a month with 100,000 answers, 1,000 may be slower.

### GameAnswerAckBudgetBurn

The alert doesn't wait for the month. It measures how fast the budget goes, the **burn rate**: the share of slow answers divided by the 1% allowed. At a burn rate of 1 the budget lasts exactly 30 days; at 14.4 it's gone in about 2 days.

| Severity | Fires when | Means |
|---|---|---|
| `critical` | burn > 14.4 over 1 h and over 5 min, or > 6 over 6 h and over 30 min, with at least 300 answers in the long window (1 h or 6 h) | 2% of the month's budget gone in an hour, or 5% in 6 hours |
| `warning` | burn > 3 over 24 h and over 2 h, with at least 300 answers in the 24 h | 10% of the month's budget gone in a day |

Each rule has a long window (enough budget spent to matter) and a short one (still burning now), so it fires only while the problem lasts and resolves minutes after it ends. Prometheus keeps 24 h (ADR 0053), so no window is longer.

**The floor: 300 answers** (ADR 0113). In a quiet hour a handful of slow answers is a large share: 4 slow out of 27 (a synthetic check against pods that just started) is 15%, a burn of 15. So each rule judges its long window only once it holds 300 answers. A room of 6 answers about 14 times a minute and a game holds about 16 answers ([the load test](../benchmarks/game-load.md)), so 300 is about 19 games, and one slow game is 5% of it: under both page thresholds (14.4% and 6%), so one bad game can't page. It can still open a ticket (over 3%) in a day of barely 300 answers. Below the floor, answers that stay slow still raise [`GameAnswerAckSlow`](game.md#gameanswerackslow), a ticket after 10 minutes.

The recording rules `game:answer_ack_slow:ratio_rate<window>` hold the share of slow answers per namespace, and `game:answer_ack:increase<window>` how many answers each long window holds.

## Impact on players

A slow acknowledgement is an answer that hangs after "send": the player waits, then sees it count. At 250 ms most players don't notice; at a second or more they do, and they resend.

## Diagnose (first 5 minutes)

1. How bad, and since when (Grafana → Explore, or Prometheus):
   ```promql
   game:answer_ack_slow:ratio_rate5m          # the share of slow answers now
   game:answer_ack_slow:ratio_rate1h / 0.01   # the burn rate over the last hour
   histogram_quantile(0.95, sum by (namespace, le) (rate(game_answer_ack_seconds_bucket[5m])))
   ```
2. The cause is almost always one of the game's: follow [`GameAnswerAckSlow`](game.md#gameanswerackslow) in the game runbook (Redis first, then the game pods' CPU and players per pod).
3. Few answers make a noisy ratio: with 20 answers an hour, two slow ones are 10%. The alert needs 300 in its long window; check the traffic: `game:answer_ack:increase1h` (and `increase6h`, `increase24h`).

## Fix

The game runbook's Fix, by cause. If the pods are saturated and the autoscaler is behind or at its maximum, see [autoscaling.md](autoscaling.md).

## Verify

`game:answer_ack_slow:ratio_rate5m` under 0.01, and the alert resolves: the `critical` one within minutes (its short windows), the `warning` one within about 2 hours.

## Roll back or escalate

A release that made acknowledgements slow: roll the game image back (the game runbook's Roll back).

## Prevention

- The load test on EKS (`docs/benchmarks/`) measures the acknowledgement time against players per pod; the autoscaling target stays below where it degrades.
- The 300-answer floor keeps a handful of slow answers in a quiet hour from paging (ADR 0113). If a page still comes from too little traffic, raise the floor from what the traffic was, and keep a unit test where it pages.
