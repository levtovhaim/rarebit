# 0118. Prod starts its own nightly teardown: a CronJob in the cluster runs teardown.yml through a GitHub App, and GitHub's schedule stays as a second trigger

- **Status:** accepted; supersedes ADR 0075 in part (GitHub's schedule as the nightly teardown's only trigger, and a run that tears down whenever it starts)
- **Date:** 2026-12-03
- **Deciders:** platform owner

## Context

- The nightly teardown is the guard against a forgotten prod billing all night (ADR 0075, rule 6). It rested on one thing: `teardown.yml`'s `schedule`, at 21:17 UTC.
- **GitHub's scheduler hardly fired for this repository.** From 2026-11-27 to 2026-12-03 it created 3 scheduled runs of about 49 due, across all workflows:
  - `teardown`: none at 21:17 on 2026-12-01 or 2026-12-02, and one at 16:51 on 2026-12-02, about 19.5 hours after the first night it missed;
  - `previews`' hourly janitor: 1 of about 46;
  - the weekly runner policy canary: 1 of 1, 13 hours late.
- Every workflow was `active`, each file was on `main`, the cron minutes were off the top of the hour, and the repository was busy every day. GitHub documents that scheduled runs can be delayed under load, and that some are dropped.
- A teardown is needed only while prod is up, and while prod is up a Kubernetes CronJob runs on time: the cluster's own controller starts it, with a deadline for a missed start.
- **A late run is a hazard of its own:** a scheduled run that starts at 16:51 takes prod down in the middle of a working session, since the workflow checked only `KEEP_ALIVE_UNTIL`.

## Decision

- **A CronJob in prod starts `teardown.yml` on `main` at 21:17 UTC** (`deploy/platform/teardown-trigger`, a prod-only add-on in its own namespace). It only starts the workflow, with no input; the workflow keeps every check it had: `KEEP_ALIVE_UNTIL`, the `teardown` environment admitting `main` only, its role (ADRs 0075, 0109). The workflow runs one at a time, so the CronJob and GitHub's schedule can both fire.
- **It acts as a GitHub App of its own, `rarebit-teardown-trigger`,** with Actions: read and write (and the Metadata: read every App has), on this repository only. Each run signs a JWT with the App's key, takes an installation token limited to this repository and to Actions, starts the workflow, and revokes the token on every path.
- **The App's ID and key live in SSM** as write-only SecureString parameters under `/rarebit/global/teardown-trigger` (the `_global/teardown-trigger` unit, written from a person's shell, as the alert destinations are, ADR 0110). They're tagged `Env=global`, so no teardown removes them. External Secrets reads them by exact name into a Secret that only the trigger's CronJobs mount.
- **A fence keeps those parameters in their namespace** (`platform/policies/global-parameters-fence.yaml`): the API server refuses any ExternalSecret that names a `/rarebit/global/teardown-trigger/` parameter outside the namespace `teardown-trigger`, an alerting one outside `monitoring`, any other `/rarebit/global/` parameter, or a search (`dataFrom.find`) or extraction there.
- **A run that isn't forced goes only from 21:00 to 02:59 UTC.** Outside that window it leaves prod up and says so; a person who wants prod down at another time runs the workflow with `force`.
- **A second CronJob, suspended, only checks:** started by hand, it proves the App can start the workflow, with a read-only token, without starting it.
- **Failures show:** a failed start fails the Job, and Kubernetes' `KubeJobFailed` alert reaches Slack; a failed or cancelled teardown run opens an issue (or comments on the open one); `platform/env.sh up` warns when the parameters are missing.
- **GitHub's schedule stays** in `teardown.yml`, as a second trigger.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep GitHub's schedule only, at another minute | The minute was already off the hour, and every workflow's schedule missed, not one |
| An EventBridge schedule and a Lambda in AWS that start the workflow | The same credential, plus a function, its role and its logs to own |
| Tear down from AWS itself (a Lambda or CodeBuild with delete rights) | A second teardown path with the power to delete prod, beside the reviewed one |
| A scheduled task on the operator's machine | Runs only while that machine is on |
| A Slack alert when prod is still up late | Tells a person; nothing happens if no one reads it |
| The workflow's own `GITHUB_TOKEN`, or a person's token | No workflow is running to hold the first; the second is a person's whole account |
| A second secret store with its own IAM role for the App's key | More IAM for the same effect as the fence; the fence also covers the alerting parameters |

## Consequences

- **Good:**
  - the guard runs exactly while there's something to guard, and doesn't depend on GitHub's scheduler;
  - the teardown itself is unchanged: one reviewed path, one role;
  - a late scheduled run no longer takes prod down mid-session.
- **Bad / risks:**
  - **The App's key, if it leaks, carries Actions: write on this repository.** Its holder can:
    - start any workflow that accepts a manual run: a teardown with `force` (which skips `KEEP_ALIVE_UNTIL` and the window), a CI run on `main` that pushes images and opens a promotion that merges itself, the runner measurements;
    - disable a workflow (the teardown itself, or `ci.yml`, which stops every merge);
    - cancel a run, a teardown in the middle of a destroy included, which leaves a Terraform lock only a person may break;
    - delete runs and their logs, and approve a fork's pending runs.
    The key is in SSM, write-only, and in one Secret in one namespace; the token each run takes is scoped to Actions and revoked. If it leaks: suspend the App's installation first (`docs/runbooks/eks.md`).
  - **What can already read every Secret can read this one:** External Secrets, Argo CD and the operators. The fence stops other ExternalSecrets from copying the key elsewhere; it doesn't change their RBAC.
  - **Before the parameters exist,** the CronJob fails every night (`KubeJobFailed`), and only GitHub's schedule is left.
  - **A cluster up but broken (no nodes) can't start anything;** the operator's own `down`, the failed-run issue and the budget alerts remain.
- **Follow-ups:** none planned. Rotate the App's key as `docs/runbooks/eks.md` says.

## How we'll know it was right

- Every night prod is up, a `teardown` run starts at about 21:17 UTC with the event `workflow_dispatch` by the App, and prod is down by about 21:40.
- No night passes with prod up and no run, and no run takes prod down outside the window without `force`.
