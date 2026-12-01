# 0100. Alerts come from git as PrometheusRules, are unit-tested offline, and go through Alertmanager to one Slack channel

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- **Prometheus scrapes every service** (ADRs 0053, 0055), on kind and in prod, but **nothing alerts**: no Alertmanager, no rules of our own (#85, #23).
- **The runbooks exist** (`docs/runbooks/`), and each says which alerts should point at it; each alert must link to its runbook, and fire once on purpose before it counts.
- **No paid paging service.** The project runs on free plans; prod is up only during work sessions (ADR 0075).
- **The game's user-facing signal** is how fast an answer is acknowledged (`game_answer_ack_seconds`): it has no SLO yet (`catalog/game.yaml`).
- **Prometheus keeps 24 hours** (ADR 0053), in its pod's `emptyDir`.

## Decision

**Rules in git, as a folder add-on.** `deploy/platform/alerts/` holds one PrometheusRule per area (game, validator, the SLO, Kyverno, KEDA), in `monitoring`; Argo CD syncs it in every environment with Prometheus (`deploy/envs/<env>/platform/alerts.yaml`), like the dashboards. Every expression is per namespace, so a preview's game alerts on its own.

**Two severities**, which the runbook template already uses: `critical` is a page, `warning` a ticket.

**Every alert is tested before it merges** (`deploy/test/alerts.sh`, in `make deploy`):
- `promtool check rules`, then `promtool test rules` with `deploy/test/alerts/*.test.yaml`: for each alert a series where it fires (at each severity it has, with its exact labels and annotations) and one where it stays quiet;
- each alert has a severity Alertmanager routes, a summary, a description, and a `runbook_url` to its own section (`### <AlertName>`) of a runbook that names it on its Alert(s) line;
- promtool and amtool are pinned in `.mise.toml` at the versions the chart runs (Prometheus 3.16.0, Alertmanager 0.35.0), so the offline parsers are the live ones.

**Alertmanager** in kube-prometheus-stack, configured in its values (the same file for every environment):
- every alert goes to one Slack channel through an incoming webhook (Slack's free plan); pages repeat hourly, tickets every 12 hours; `info` alerts, `Watchdog` and `InfoInhibitor` go nowhere; a page hides the ticket of the same name and namespace;
- the webhook's URL is a secret: Alertmanager reads it from a file in the optional Secret `alertmanager-slack`, never from git. Without the Secret it runs and holds every alert, and each notification fails, which the chart's `AlertmanagerFailedToSendAlerts` reports;
- routes come from this config only: the chart's default would merge every `AlertmanagerConfig` in every namespace, so it reads them from `monitoring` only;
- a preview's alerts (namespaces `pr-<number>`) go nowhere: a pull request whose game never gets ready shouldn't page;
- its API has no authentication, so a NetworkPolicy admits only Prometheus, its own config reloader and Grafana;
- no service account token: it never calls the API;
- `amtool check-config`, its templates and its routes (`amtool config routes test`) are tested offline too.

**One SLO: 99% of answers acknowledged within 250 ms** (`catalog/game.yaml`). The share of slow answers is recorded per namespace over 5 m, 30 m, 1 h, 2 h, 6 h and 24 h, from the histogram's 250 ms bucket. One alert, `GameAnswerAckBudgetBurn`, with a long and a short window each:
- page: burn rate 14.4 over 1 h and 5 m, or 6 over 6 h and 30 m (2% or 5% of a 30-day budget gone);
- ticket: burn rate 3 over 24 h and 2 h (10% in a day).
No window is longer than the 24 h Prometheus keeps.

**Kyverno's new violations alert** (`PolicyViolation`): its admission and reports controllers get ServiceMonitors, and the rule counts admission results only, since background scans count old violations again each pass.

## Alternatives considered

| Option | Why not |
|---|---|
| Rules in each service's values, rendered by the shared chart | PromQL and Alertmanager's `{{ }}` templates inside Helm templates need escaping everywhere, and the rules aren't the service's to change alone: they're the on-call contract |
| `additionalPrometheusRulesMap` in kube-prometheus-stack's values | One file for everything, and a rule change re-renders the whole stack; a folder of PrometheusRules is testable file by file |
| PagerDuty, Opsgenie | Paid for real use; Slack's incoming webhooks are free and enough for one person on call |
| Email through SMTP | Needs SMTP credentials, and the address itself would sit in Alertmanager's config, in git |
| The URL in SSM through External Secrets in prod | The right home, but prod's SSM parameters are made and destroyed with the environment (ADR 0071); the webhook outlives it. A follow-up decides where it lives |
| A burn-rate SLO with a 3-day window | Prometheus keeps 24 h; a longer window would silently measure less than it says |
| SLOs for the validator too | Its errors already go to the room vote; one SLO on what players feel first, more once this one has data |

## Consequences

- **Good:**
  - An alert can't merge without a runbook section, a severity that routes, and a test where it fires and one where it stays quiet; a renamed alert breaks its tests.
  - A broken Alertmanager config fails `make deploy`, not the cluster.
  - The webhook's URL never reaches git or a log.
- **Bad:**
  - Without the Secret (kind by default), `AlertmanagerFailedToSendAlerts` fires all the time. That's true, and the runbook says how to add the Secret.
  - Prometheus's 24 h and its `emptyDir` mean a restart resets every window: the SLO alert is blind for up to the long window after one.
  - `Watchdog` goes nowhere: if the whole alerting path is down, nothing outside the cluster notices.
- **Accepted risks** (from the security review):
  - **In prod, any pod can reach Alertmanager's API** until prod's VPC CNI enforces NetworkPolicies (`enableNetworkPolicy`, with #72): a compromised game pod could silence every alert, or post one of its own with a link of its choosing. kind enforces the policy today. Prod is up only during work sessions, with its operator watching.
  - **Grafana can read the webhook's URL:** its namespaced Role reads Secrets in `monitoring` (its dashboard sidecar watches ConfigMaps and Secrets). A compromised Grafana could post to the channel; the runbook says how to replace and revoke the webhook.
- **Follow-ups:** the webhook's URL in prod (where it lives across `plat env down`); a dead man's switch; a minimum-traffic condition on the SLO page if quiet hours page.
