# 0135. An alert when prod is still up in the morning: a PrometheusRule in prod's own Prometheus, not a check from outside

- **Status:** accepted
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- Prod is meant to be up for a working session and down otherwise. The nightly teardown takes it down at 21:17 UTC (ADRs 0075, 0118); a run that fails or is cancelled opens an issue.
- **A teardown that never starts says nothing.** GitHub's schedule skipped most nights in early December (ADR 0118), and the in-cluster trigger fails quietly if its App's parameters are missing, apart from `KubeJobFailed` at 21:17, when no one is likely to look. A prod left up costs about $0.37 to $0.56 an hour, about $5 a night.
- The daily budget and the cost anomaly monitor see it only after billing catches up, a day later.
- A suggestion from outside (issue #299) was a scheduled check each morning, from GitHub's schedule or Cost Explorer, that alerts when anything tagged for the environment still exists.

## Decision

- **An alert, `ProdUpOvernight`, in the alerts add-on** (`deploy/platform/alerts/teardown.yaml`), evaluated by prod's own Prometheus and sent to the Slack channel as a ticket (`severity: warning`) through Alertmanager (ADRs 0100, 0110).
- **It fires between 05:00 and 09:00 UTC** when the cluster has EC2 nodes (`kube_node_info`'s `provider_id`) and is more than 6 hours old (its `kube-system` namespace's creation time): it stayed up through the night. A cluster started for a morning session is younger, and a kind cluster has no EC2 nodes, so neither fires it. `keep_firing_for: 10m` rides over a kube-state-metrics restart.
- **It's informational.** It can't read `KEEP_ALIVE_UNTIL`, a GitHub repository variable, so a prod kept up on purpose fires it too; the runbook's first step is to check that variable (`docs/runbooks/eks.md` → ProdUpOvernight).

## Alternatives considered

| Option | Why not |
|---|---|
| A scheduled GitHub workflow that looks in AWS each morning | GitHub's schedule is the trigger that skipped most nights (ADR 0118); it would also need a role that reads the account |
| Cost Explorer each morning | Its data lags by about a day, and each call costs $0.01 |
| An EventBridge schedule and a Lambda in AWS | Always-on resources with their own role, code and logs to own, for one message a morning. The right next step if leftovers outside the cluster need watching |
| Take prod down from the alert | A second path that deletes prod, beside the reviewed teardown (ADR 0118 rejected the same) |
| A page (`critical`) | It fires for a prod kept up on purpose too |

## Consequences

- **Good:**
  - it exists exactly while the cluster does, which is when it's needed, and costs nothing;
  - it reuses the tested path: unit tests offline (`deploy/test/alerts.sh`), the Slack route, the heartbeat that reports a dead Alertmanager.
- **Bad / risks:**
  - **It sees only a cluster.** What a half-finished teardown leaves after the cluster is gone (the NAT instance, an address, a volume) is the failed-run issue's, the budget's and `platform/env.sh status`'s to find.
  - **Prod up with its alerting broken stays silent:** the heartbeat then emails "down", the same email a normal teardown causes each night.
  - A "resolved" message comes at about 09:10 UTC, when the window ends, while prod is still up; the runbook says so.
  - It can't fire on kind, so it can't be fired on purpose there; its unit tests cover it.
- **Follow-ups:** none planned.

## How we'll know it was right

A morning after a teardown that didn't happen, the channel has the message before 09:00 UTC, and no message comes after a night prod was down or a morning it was started fresh.
