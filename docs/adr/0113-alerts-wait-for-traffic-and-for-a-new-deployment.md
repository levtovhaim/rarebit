# 0113. The SLO's burn alerts wait for 300 answers, and the readiness pages wait until a Deployment is 10 minutes old

- **Status:** accepted; settles ADR 0100's follow-up on a minimum-traffic condition
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **The answer SLO's burn alerts (ADR 0100) judge a share, with no floor.** In a quiet hour, a handful of slow answers is a large share: 4 slow out of the 27 a synthetic check makes (3 players, 10 rounds) is 15%, a burn of 15, over the page's 14.4. That happens right after an environment comes up, when the first answers meet pods that just started. ADR 0100 left a minimum-traffic condition as a follow-up.
- **`GameNotReady` and `ValidatorNotReady` page when no pod of the Deployment is ready**, after 2 and 5 minutes. On a new environment (`plat env up`) the Deployments exist minutes before their pods can be ready: Argo CD syncs every application at once, nodes come from Karpenter, Secrets from External Secrets, and the validator waits for its first migrate, which waits up to 10 minutes for Postgres (ADR 0056). So both can page on every bring-up, for nothing.
- **The rates, from the load test** (`docs/benchmarks/game-load.md`, 2026-12-01): 10 rooms of 6 players made 323 answers in 20 games over about 140 s. A room answers about 14 times a minute while it plays, and a game holds about 16 answers.

## Decision

- **Each burn alert judges its long window only once that window holds at least 300 answers** (`game:answer_ack:increase1h`, `increase6h` and `increase24h`, recorded next to the ratios in `deploy/platform/alerts/answer-ack-slo.yaml`). The page's 1 h pair needs 300 in its hour, its 6 h pair 300 in its 6 hours, the ticket 300 in its 24 hours.
  - 300 is about 19 games. One slow game is 5% of it, under both page thresholds (14.4% and 6%): **one bad game can't page.** At 14.4% the 1 h pair needs 44 slow answers, at 6% the 6 h pair needs 19.
  - The ticket's threshold is 3%, so one slow game in a day of barely 300 answers can still open a ticket. A ticket is read in working hours; that's accepted.
- **`GameNotReady` and `ValidatorNotReady` stay quiet while their Deployment is under 10 minutes old** (`kube_deployment_created`, from kube-state-metrics' deployments collector), then count their `for` as before:
  - **an existing Deployment** with no ready pod pages after 2 minutes (game) or 5 minutes (validator), as before;
  - **a new Deployment that never gets ready** pages 12 minutes (game) or 15 minutes (validator) after it was created;
  - 10 minutes is the wait the platform already allows its slowest dependency: the first migrate's wait for Postgres. A migrate that gives up fires `ValidatorMigrateFailed` on its own, with no `for`.
  - **The age is an `unless`, not an `and`:** without `kube_deployment_created` (kube-state-metrics changed, or its collector off), the alert works as before rather than never.
- **Unit-tested both ways** (`deploy/test/alerts/*.test.yaml`, run by `make deploy`): the burn alerts stay quiet on 30 answers that are all slow, and page once 6 answers a minute of the same share fill the 1 h window; the readiness alerts stay quiet through a bring-up, page on an old Deployment, page on a new one that never gets ready, and page without the creation metric.

## Alternatives considered

| Option | Why not |
|---|---|
| A floor on slow answers instead of all answers (e.g. at least 20 slow) | It reads the same in a busy hour and a quiet one, so it doesn't say whether the share means anything. The floor on all answers is the sample size the share is judged on |
| A different floor per window or severity (e.g. 600 for the ticket, so one game can't open it either) | Two numbers to explain for a ticket; one floor, with the ticket's residual stated, is simpler |
| A longer `for` on the readiness pages (15 minutes) | It would delay every real outage of a running game by 13 minutes, to cover only the first minutes of a new one |
| An Alertmanager inhibit rule during bring-up | Nothing marks a bring-up for a rule to inhibit on, short of a separate signal (a silence from `plat env up`), which a failed bring-up would also hide |
| Waiting until the Deployment was ready once | A new environment that never gets ready would never page |

## Consequences

- **Good:**
  - a quiet hour, or a check right after `plat env up`, doesn't page on a handful of answers;
  - a bring-up doesn't page, and a failed one still does, at a stated time;
  - a running service pages as fast as before.
- **Bad / risks:**
  - **below 300 answers, a real slowdown doesn't burn-page:** a namespace with little traffic relies on `GameAnswerAckSlow` (a ticket after 10 minutes of a slow p95);
  - **a Deployment deleted and made again gets the 10 minutes again,** like a new one;
  - **the floor rests on one local load test's answer rate.** Real players may answer more or less often per game.

## How we'll know it was right

- No burn page and no readiness page on a `plat env up` that comes up healthy.
- A burn page in prod comes with at least hundreds of slow answers behind it, not a handful.
