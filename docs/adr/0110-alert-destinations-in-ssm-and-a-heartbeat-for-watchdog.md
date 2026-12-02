# 0110. Prod's alerts reach a person: the Slack webhook and a heartbeat check live in SSM for External Secrets, and Watchdog pings the heartbeat

- **Status:** accepted; supersedes ADR 0100 in part (the webhook's Secret made by hand, and `Watchdog` going nowhere)
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **Alertmanager sends every alert to Slack** through an incoming webhook whose URL it reads from a file in the optional Secret `alertmanager-slack` (ADR 0100). In prod nothing makes that Secret: neither `platform/env.sh` nor the runbook does, so after each `plat env up` every notification fails (#221).
- **`AlertmanagerFailedToSendAlerts` goes to the same receiver,** so the alert that says delivery is broken is delivered by what's broken.
- **`Watchdog` goes nowhere.** It always fires, so that something outside the cluster can notice when it stops: when Prometheus, Alertmanager, the cluster or its network is gone. Nothing outside listens.
- **prod is ephemeral** (ADR 0075): its SSM parameters under `/rarebit/prod` are made and destroyed with each cluster (ADR 0071). A webhook URL has to outlive it: it comes from Slack once, and a person shouldn't paste it at every up.
- **External Secrets already runs in prod** (ADR 0071), with Pod Identity, reading `/rarebit/prod/*`.
- **An up waits until every Argo CD Application is Synced and Healthy** (`platform/env.sh`, 25 minutes, then it stops). Argo CD calls an ExternalSecret Degraded when its `Ready` condition is False, and External Secrets' default (`deletionPolicy: Retain`) sets it False when a parameter is missing. So an ExternalSecret for a parameter nobody has made yet would stop every up.
- **Free plans only** (ADR 0100).

## Decision

**Two SecureString parameters in `_global`,** made by `infra/live/_global/alerting` (module `infra/modules/alert-destinations`), named once in `infra/live/_global/shared.hcl`:
- `/rarebit/global/alerting/slack-webhook-url`, the Slack incoming webhook;
- `/rarebit/global/alerting/heartbeat-url`, a heartbeat check's ping URL.

They're tagged `Env=global`, so prod's teardown role can't delete them (it removes only `Env=prod`, ADR 0075), and have `prevent_destroy`. Standard tier, AWS's own key for SSM: free, and no KMS permission for the readers.

**Write-only, from a person's shell.** Each URL is an ephemeral Terraform variable (`TF_VAR_slack_webhook_url`, `TF_VAR_heartbeat_url`) that reaches only the parameter's write-only `value_wo`: it's in neither the plan nor the state, as with the gitops unit's passwords (ADR 0071). Terraform can't see a new value, so a version in the unit says when to write one (rotation: a new URL and the version raised by one). The module checks each URL's shape before anything is written. The unit is in `private_state_units`: the pull request plan role is denied the parameters' values, which a refresh reads, and has no URLs, so the plan workflow skips it (ADR 0042).

**prod's External Secrets reads exactly these two,** by ARN (`GetParameter`, `GetParameters`; no `GetParametersByPath`): the eks module's `shared_parameter_arns`, which the prod/eks unit builds from `shared.hcl`. Allowed whether or not they exist yet: a missing one reads as missing, not as denied.

**Two ExternalSecrets in `monitoring`** (`deploy/platform/external-secrets-config`):
- `alertmanager-slack`, key `url`;
- `alertmanager-heartbeat`, keys `url` and `fail-url` (the same URL plus `/fail`, the check's failure path), from one parameter through a template.

Both with `deletionPolicy: Delete` and `creationPolicy: Owner`: a missing parameter is skipped, no Secret is made, and the ExternalSecret stays `Ready` (read in External Secrets 2.15.0's controller: with any policy but Retain, a missing parameter is skipped, and an empty result with Delete is marked done; and in Argo CD 3.6.3's health check, which reads only `Ready`). So until a person makes the parameters, an up isn't held and the Applications are Healthy.

**Alertmanager** (`deploy/platform/kube-prometheus-stack/values.yaml`):
- `Watchdog` goes to the `heartbeat` webhook receiver every minute (`group_interval` and `repeat_interval` 1 m: a resend on the first flush after a minute, so every 1 to 2 minutes);
- `AlertmanagerFailedToSendAlerts` goes to `heartbeat-fail` (the check's failure path) and to Slack: whichever still works carries it;
- each URL is a file (`url_file`, `api_url_file`) in an optional Secret's volume: the pod starts without them and reads the file at each notification (read in Alertmanager 0.35.0's webhook notifier, which also redacts the URL from the errors it logs);
- everything else routes as ADR 0100 says.

**The heartbeat is healthchecks.io's free plan:** a check with a 2-minute period and a 5-minute grace emails its account when no ping comes for 7 minutes, and at once on a `/fail` ping. Any service with a ping URL, an https path and a failure path works the same way.

**`platform/env.sh up` warns** about each missing parameter (from its name and metadata, never its value) at its start and once more at its end, and never stops for it.

**Tested offline** (`make deploy`, `make infra`): the routes with `amtool config routes test`, each receiver's file in its optional Secret, Watchdog's repeat within 5 minutes, no URL in Alertmanager's config or in any file git tracks (the shapes Slack and healthchecks.io give), the ExternalSecrets reading exactly `shared.hcl`'s parameters with `deletionPolicy: Delete`, `env.sh` warning about each; the module's validations and the eks module's statement with `terraform test`.

## Alternatives considered

| Option | Why not |
|---|---|
| The URL under `/rarebit/prod`, written by the gitops unit | Destroyed with every teardown: a person would have to pass it at every up, the nightly teardown included |
| AWS Secrets Manager | $0.40 per secret a month; SSM's standard tier is free, and External Secrets already reads SSM |
| The ESO policy on `/rarebit/global/*` | Anything put under it later would become readable to every ExternalSecret in `rarebit` and `monitoring`; two exact ARNs are what's needed |
| External Secrets' default `deletionPolicy` (Retain) | A missing parameter makes the ExternalSecret Degraded, and `env.sh up` stops after waiting 25 minutes for it |
| `TF_VAR_...=<url> terragrunt apply` on one line | The URL lands in the shell's history; the runbook reads it with `read -rs` instead |
| Dead Man's Snitch, Cronitor, Better Stack | healthchecks.io's free plan has 20 checks, email, a `/fail` endpoint, and is open source (it can be self-hosted if the free plan goes) |
| A second check just for delivery failures | A third parameter, and a check that never goes back to up by itself; the next Watchdog ping clears the first one |
| Pause the check from `env.sh down` and the nightly teardown (healthchecks.io's API) | A second credential (an API key) in `env.sh` and in CI; one "down" email per prod session is acceptable for now |

## Consequences

- **Good:**
  - Once a person has applied `_global/alerting`, every prod up delivers alerts with nobody's hands: the URLs never reach git, a plan, the state, a pull request or a log.
  - If the whole alerting path dies (Prometheus, Alertmanager, the cluster, its network), an email comes within about 7 minutes; if Slack fails, an email comes at once.
  - Without the parameters, nothing breaks: the ExternalSecrets are Healthy, Alertmanager runs, each notification fails and says so.
- **Bad:**
  - **Every teardown sends a "down" email** about 7 minutes after Alertmanager stops (nightly or `plat env down`), and every up an "up" email. Expected; a "down" while prod is up is the one that matters (`docs/runbooks/alerts.md`).
  - A delivery failure sends a "down" email, then an "up" one at the next Watchdog ping, a minute or two later.
  - Every plan or apply of `_global/alerting` needs both URLs in the shell: the AWS provider wants a value in the config even when it sends none.
  - kind has no External Secrets: both destinations fail there, as Slack did before, and the heartbeat's failure is one log line a minute. kind mustn't get the heartbeat's Secret: it would ping prod's check.
- **Accepted risks:**
  - **Anything that may create an ExternalSecret in `rarebit` or `monitoring`** can read both URLs through the `ssm` ClusterSecretStore: External Secrets has one IAM role for every store. The same holds for Grafana's password today.
  - **Grafana can read the heartbeat's Secret too** (its namespaced Role reads Secrets in `monitoring`, ADR 0100). With the URL, someone could keep the check green while alerting is down: replace it (a new check, the version raised) if it leaks.
  - **The pings carry the alert's labels and annotations** (pod and namespace names, Alertmanager's in-cluster address) into healthchecks.io's ping log; never a secret.
- **Follow-ups:** pause the check from `env.sh down` and the teardown if the "down" emails get in the way.
