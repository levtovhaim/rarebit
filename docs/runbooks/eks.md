# Runbook: bring prod's EKS environment up, and tear it all down

- **Alert(s):** [`ProdUpOvernight`](#produpovernight) (a ticket), from [`deploy/platform/alerts/teardown.yaml`](../../deploy/platform/alerts/teardown.yaml): prod still up in the morning. Otherwise this runbook is the procedure, and its "What it means" table covers what goes wrong in it.
- **Service:** prod (ADRs 0046, 0047, 0070–0075):
  - `infra/live/prod/network`, `infra/live/prod/eks` and `infra/live/prod/gitops` (Argo CD and the root);
  - from git, through Argo CD: the add-ons in `deploy/envs/prod/platform` and the services in `deploy/apps` with `deploy/envs/prod`;
  - `infra/live/_global/backups`, where Postgres waits while prod is down (ADR 0073);
  - `infra/live/_global/alerting`, where Alertmanager's notifications go: the Slack webhook and the heartbeat check, read by External Secrets on every up (ADR 0110);
  - only while prod has a domain of its own (`prod_domain`, empty by default, ADR 0186): `infra/live/_global/dns`, its hosted zone and certificate (ADR 0125, The domain), and `infra/live/_global/standby-page`, what it shows while prod is down (ADR 0161, The domain → The standby page).
- **Severity:** page while players are on it, ticket otherwise
- **Last fired on purpose:** 2026-11-27, by hand with Helm (before Argo CD): the game played on a phone and by the bots, and torn down with a clean leak check. On Argo CD: see the sprint's pull request. `ProdUpOvernight`: only in its unit tests (`deploy/test/alerts/teardown.test.yaml`); firing it for real means leaving prod up overnight, a few dollars.

**AWS is on demand (ADR 0186).** The account may have been emptied: then [aws-on-demand.md](aws-on-demand.md) → Go back to AWS comes before the first `up`. `up` and the nightly teardown both need the repository variable `AWS_ENABLED` to be `true`.

Everything here changes AWS or the cluster, so a person runs it (CLAUDE.md rule 2), in WSL, from the repo root (mise sets `AWS_PROFILE=rarebit` there), with `aws login --profile rarebit` done; or the nightly teardown runs `down` (ADR 0075). Two values come from `.mise.local.toml`, which git ignores:
- `RAREBIT_AWS_ACCOUNT_ID`;
- `RAREBIT_ADMIN_CIDR`, your own address as a `/32` (`curl -s https://checkip.amazonaws.com`). It's the only address the cluster's API answers.

**One command each way** (`platform/env.sh`, ADR 0049; `plat env up` and `plat env down` call it):

```bash
bash platform/env.sh up       # network, cluster, Argo CD; then Argo CD deploys the rest from git (about 25 minutes)
bash platform/env.sh down     # Postgres's backup, the services and the ALB, Karpenter's nodes, then Terraform (about 20 minutes)
bash platform/env.sh status   # read-only: the cluster, its nodes, the game's link, Argo CD's Applications, what bills
```

- **Before anything else,** it checks the tools, that you're logged in to the project account, and that `RAREBIT_ADMIN_CIDR` is your current address. `up` also checks that `AWS_ENABLED` is `true`: without it the nightly teardown does nothing (ADR 0186).
- **Run `aws login --profile rarebit` right before,** so the login lasts the whole run.
- **Without `--yes`,** Terraform shows each plan and asks. **With `--yes`,** nothing asks.
- **When it stops,** it names the step. Fix the cause with the table below, then run the same command again. Every step can run again.
- **Argo CD deploys main.** To try a branch first, push it and set `RAREBIT_PROD_REVISION=<branch>` for `up` (and back to main after it merges).

**Cost while it's up:** about $0.37/h with Karpenter's nodes on spot, about $0.56 on-demand (`docs/cost.md`): the control plane, one on-demand node, Karpenter's nodes, the NAT instance and the public addresses, the ALB and the volumes. The nightly teardown takes it down at 21:17 UTC while `AWS_ENABLED` is `true`, unless `KEEP_ALIVE_UNTIL` is later (Prevention).

## What it means

| Symptom | What's wrong |
|---|---|
| `env.sh` stops: `RAREBIT_ADMIN_CIDR is …, but your address is now …` | Your public address changed. Set the new `/32` in `.mise.local.toml`, then run again. `down` needs it too: without `kubectl`, nothing would delete the ALB |
| `env.sh` stops: `logged in to another AWS account` | `AWS_PROFILE` or your login points elsewhere. Run `aws login --profile rarebit` |
| `env.sh up` stops: `the repository variable AWS_ENABLED isn't true` | AWS is off for CI, so nothing would take a forgotten prod down at night: `gh variable set AWS_ENABLED --body true`, once the account is ready ([aws-on-demand.md](aws-on-demand.md) → Go back to AWS) |
| `env.sh up` stops: `origin has no branch …` | `RAREBIT_PROD_REVISION` names a branch GitHub doesn't have: push it, or unset the variable |
| The `eks` apply fails creating the teardown's access entry | `gha-teardown` doesn't exist yet: apply `_global/github-oidc` first (Bring up, step 0) |
| `terragrunt` in `eks` or `gitops` fails with `… is not in private_state_units` | Someone took it out of `infra/live/_global/shared.hcl`: its state would become readable by pull request plans (ADR 0042) |
| The `gitops` apply fails: `no matching ACM Certificate found` | `prod_domain` in `shared.hcl` has no issued certificate yet: its name servers aren't set at the registrar, ACM hasn't checked since, or it gave up after 72 hours (The domain, steps 3 and 4) |
| `env.sh up` stops: `no hosted zone for …` | `prod_domain` is set, and `_global/dns` wasn't applied (The domain, step 2) |
| `env.sh up` stops: `HTTP on the ALB doesn't redirect to HTTPS` or `… no Strict-Transport-Security header` | The ALB has its HTTPS listener but not all of its settings: the controller's log names the one it refused (`kubectl -n aws-load-balancer-controller logs deploy/aws-load-balancer-controller`) |
| `env.sh up` waits at `The ALB` | The controller isn't up, or can't make the ALB. With a domain, its log may say `no certificate found for host`: the certificate isn't issued (The domain). Otherwise `kubectl -n argocd get application aws-load-balancer-controller` (Synced/Healthy?), then `kubectl -n aws-load-balancer-controller logs deploy/aws-load-balancer-controller`: a missing subnet tag, its Pod Identity role, or no VPC named `rarebit-prod` |
| Every Application in `rarebit` fails: `namespaces "rarebit" not found` | The app namespace wasn't made before Argo CD's first sync (Bring up, step 2): Argo CD's `namespace` Application shows its own destination namespace as Synced while it's missing, and never makes it. Apply it, then push any commit or sync the Applications again |
| `kube-prometheus-stack` stays `Progressing`, with no Prometheus pod | The operator started before its CRDs and logged `prometheuses … not installed`: it never runs that controller. `kubectl -n monitoring rollout restart deployment kube-prometheus-stack-operator`. A new cluster syncs CRDs in wave 0, the operator in wave 1 and Prometheus in wave 2, so it doesn't happen there |
| `kube-prometheus-stack`'s sync stays Running: `waiting for healthy state of …/Prometheus` | A wave order that waits for Prometheus before its operator (fixed in git): end the sync with `kubectl -n argocd patch application kube-prometheus-stack --type merge -p '{"status":{"operationState":{"phase":"Terminating"}}}'`, and Argo CD syncs again from the latest commit |
| An Application stays `Progressing` or `Degraded` | `kubectl -n argocd get application <name> -o yaml` → `status.conditions` and `status.operationState.message`. A sync that waits on a CRD (`postgres`, `karpenter-nodes`, the ExternalSecrets) retries for about 20 minutes, then stops: `kubectl -n argocd patch application <name> --type merge -p '{"operation":{"sync":{}}}'` starts it again |
| `env.sh up` stops: `wait-add-on-kinds: still missing …`, or a service has no ServiceMonitor or ScaledObject while its Application is Synced and Healthy | Is the CRD there (`kubectl get crd servicemonitors.monitoring.coreos.com scaledobjects.keda.sh`)? If not, its add-on failed: `kubectl -n argocd get application kube-prometheus-stack keda`. If it is, Argo CD's controller missed the kind (ADR 0183). Keep its log first (`kubectl -n argocd logs argocd-application-controller-0 > controller.log`), then restart it: `kubectl -n argocd rollout restart statefulset argocd-application-controller`. It reads the kinds at start, and the services get their objects within a few minutes. Then run `up` again, or only its check: `bash deploy/wait-add-on-kinds.sh <context> prod`. Without the restart it heals itself within the hour |
| Pods stuck `Pending`, and no new node | Karpenter: `kubectl -n karpenter logs deploy/karpenter`. The NodePool's limits, an instance type the account's plan refuses (`not eligible for Free Tier`), or no spot capacity |
| A node from Karpenter never becomes Ready | Its role's access entry or its security group: `kubectl get nodeclaims`, then the instance's console output in the EC2 console |
| `redis` or `grafana-admin` Secret missing | External Secrets: `kubectl get externalsecret -A` (the `READY` column and its message). `AccessDenied` means the Pod Identity association or the parameter's path |
| `env.sh up` warns that `/rarebit/global/alerting/...` is missing | Nobody has written that destination yet: alerts reach no one there, and `AlertmanagerFailedToSendAlerts` fires. `docs/runbooks/alerts.md` → Turn delivery on. The up goes on: its ExternalSecret stays Ready with no Secret (ADR 0110) |
| `env.sh up` warns that `/rarebit/global/teardown-trigger/...` is missing | The nightly trigger's GitHub App isn't set up: prod won't start its own teardown, and only GitHub's schedule is left, which skips most nights. Take prod down yourself, and set the trigger up (The nightly trigger, below). The up goes on (ADR 0118) |
| `KubeJobFailed` for a `teardown-trigger-…` Job | Its log says why: `kubectl -n teardown-trigger logs job/<name>`. `no App ID or key`: the parameters aren't set (The nightly trigger). `the App's installation … HTTP 404`: the App isn't installed on the repository. `an installation token: HTTP 422`: the App lost its Actions permission. `dispatching teardown.yml: HTTP 4xx`: the workflow is disabled, or renamed. Meanwhile take prod down yourself |
| An issue "teardown: a run failed, prod may still be up" | A teardown run failed or was cancelled, and prod may be partly up and billing: read the run it links, then Roll back or escalate (below). Close the issue once `bash platform/env.sh status` shows nothing |
| A "down" email from the heartbeat check | Expected about 7 minutes after every teardown. While prod is up, the alerting path is down: `docs/runbooks/alerts.md` |
| Postgres stays `Setting up primary` after `up` | Its restore: `kubectl -n rarebit logs -l cnpg.io/jobRole=full-recovery`. A generation with no good base backup: set `RAREBIT_PG_RESTORE_FROM` to an older one (`aws s3 ls s3://rarebit-backups-<account>-eu-central-1/prod/`), or `none` to start empty, then tear down and bring up again |
| A backup stays `pending`; the operator logs `A backup is already in progress or waiting to be started` | An earlier backup is stuck in `walArchivingFailing` (it ran while the WAL archive was failing): it never started, holds nothing, and blocks every later one. `env.sh down` deletes such backups before its own; by hand: `kubectl -n rarebit delete backup <name>` |
| `env.sh down` stops at `Postgres's last backup` | `kubectl -n rarebit describe backup <name>`. Fix it and run again, or run `down --yes`: it goes on when this generation has an earlier base backup (the WAL archive holds all but the last few minutes), and keeps the volume when it has none |
| `down --yes` fails at the leak check: `Postgres's volume … is kept on purpose` | The last backup failed and this generation had none: its data is only on that EBS volume (2 GiB, cents a month). Don't delete it. On the next `up`, before Argo CD's first sync of `postgres`, make a PersistentVolume for it and a claim `rarebit-pg-1` bound to it, and bootstrap the cluster from that volume, or start a throwaway Postgres on it and `pg_dump` the data. Ask for help: there's no script for it yet |
| `plat doctor`: `teardown env` fails | GitHub's environment `teardown` is missing, or admits other branches than main: any branch's workflow could then take the teardown role. Bring up, step 0 |
| `env.sh down` stops at `still there` (the ALB, target groups, security groups, a volume, an instance) | The controllers didn't delete them in time. Check their logs, then delete them by hand (Tear down, step 3) and run again |
| An up or down that was cut off part way (a power loss, a closed terminal, a crash) | Run the same command again: an up applies what is still missing, and a down goes on from where the last run stopped. It reads each unit's state from S3 and skips a unit whose state lists no managed resource (Terragrunt itself refuses a unit whose dependency has no outputs any more: postmortem 2026-12-10). If it stops at `prod/<unit> is locked since …`, the dead run left its lock: make sure no other up or down is running, a teardown in CI included, then run the `force-unlock` command it prints (rule 2; `docs/runbooks/terraform-state.md` → A stuck lock) and the same command again. Both check every unit's lock before they change anything; Terraform itself would wait 10 minutes for a lock (`-lock-timeout` in `infra/live/root.hcl`). After a cut-off down, run the down again, not an up: once the gitops unit's Helm releases have left its state (just before its destroy), an up stops at the gitops unit, as Helm finds Argo CD still installed |
| `terragrunt destroy` in `eks` fails: `DeleteConflict` on the Karpenter node role | Karpenter's instance profile is still attached: `kubectl delete ec2nodeclasses --all` didn't finish before the cluster went. `aws iam list-instance-profiles-for-role --role-name rarebit-prod-karpenter-node`, then remove the role from it and delete it (rule 2) |
| `terragrunt destroy` in `network` hangs on the VPC | Something a controller created is still there: an ALB, a target group, a security group, a Karpenter instance's network interface (Tear down, step 3) |
| The page loads but the game says it can't connect | `ALLOWED_ORIGINS` doesn't match the page's origin: the ConfigMap `game-origin` (Bring up, step 4) |
| `push-images.sh` fails part way | Run it again: images already pushed for that commit are kept, the rest are built |

## Alerts

### ProdUpOvernight

Between 05:00 and 09:00 UTC, prod's cluster has EC2 nodes and has been up for more than 6 hours (its `kube-system` namespace's age): it stayed up through the night, and bills about $0.37 to $0.56 an hour until someone takes it down (ADR 0135). One Slack message when it fires, and a "resolved" one at about 09:10 UTC, when the window ends: that one doesn't mean prod went down.

**It's informational.** The rule runs inside the cluster and can't read `KEEP_ALIVE_UNTIL`, a GitHub repository variable: a prod kept up on purpose fires it too. It also can't see what a failed teardown left after the cluster was gone (the NAT instance, an address, a volume): the teardown's failure issue, the daily budget and `bash platform/env.sh status` cover those.

1. **Kept up on purpose?** `gh variable get KEEP_ALIVE_UNTIL`. A time still ahead, and someone meant it: nothing to do.
2. **Otherwise, why didn't the teardown run or finish?**
   - `gh run list --workflow teardown.yml --limit 5`: a failed or cancelled run has an issue "teardown: a run failed, prod may still be up" (What it means); one that ran but left prod up "outside the nightly window" was a late scheduled run (The nightly trigger).
   - A run that failed in seconds with `AWS is off`: the repository variable `AWS_ENABLED` isn't `true` (ADR 0186). Set it.
   - No run at all last night: the trigger didn't fire. `kubectl -n teardown-trigger get jobs` and its log (`KubeJobFailed` in What it means), and GitHub's schedule skips most nights anyway.
3. **Take it down** (rule 2: a person runs it): `bash platform/env.sh down`, or from CI `gh workflow run teardown.yml -f force=true`. Then `bash platform/env.sh status` shows nothing.

## Impact on players

When it's down, there's no game at the link. A Redis restart ends the games in play; players start new ones. A spot node taken by AWS moves its game pods: their players reconnect.

## Bring up

0. **Once, before this version's first `up`:**
   - the GitHub environment `teardown`, with its deployment rule set to the `main` branch only (Settings → Environments → New environment → Deployment branches and tags → Selected branches → `main`): without that rule, any branch's workflow could take the teardown role (ADR 0075);
   - then `_global/github-oidc` (the teardown role, and `prod/gitops` among the private units) and `_global/backups` (the bucket):

   ```bash
   cd infra/live/_global/github-oidc && terragrunt apply && cd -
   cd infra/live/_global/backups && terragrunt apply && cd -
   ```

   - and where alerts go, `_global/alerting` with the Slack webhook's and the heartbeat check's URLs from your shell: the steps are in `docs/runbooks/alerts.md` → Turn delivery on. Optional: without it prod comes up, Alertmanager holds every alert and reaches no one, and `env.sh up` warns at its start and its end.

   And every time, check who you are: `aws sts get-caller-identity` must show your user in the project account.

1. **The images first:** they need no cluster, so the cluster doesn't bill while they build. CI pushes `main-<sha7>` on every merge (ADR 0061); `deploy/envs/prod/*/image-tags.yaml` pin them by digest. `env.sh up` checks each can be pulled without a login before anything bills (`deploy/check-images.sh`, [images.md](images.md), ADR 0185).

2. **The network, the cluster, then Argo CD** (about 3, 15 and 3 minutes). Read each plan before you answer `yes`:

   ```bash
   cd infra/live/prod/network && terragrunt apply && cd -
   cd infra/live/prod/eks && terragrunt apply && cd -
   aws eks update-kubeconfig --profile rarebit --region eu-central-1 --name rarebit-prod --alias rarebit-prod
   kubectl --context rarebit-prod apply -f deploy/platform/namespace/namespace.yaml   # once, before Argo CD (ADR 0051)
   cd infra/live/prod/gitops && terragrunt apply && cd -
   ```

   The gitops unit installs Argo CD, writes the cluster Secret (`kubectl -n argocd get secret in-cluster -o yaml`: the environment, the branch, the registry, Postgres's generation and the one it restores from) and the root, makes the passwords in SSM, and stops (ADR 0070).

3. **Argo CD deploys the rest from git,** retrying what waits on another add-on's CRDs:

   ```bash
   kubectl -n argocd get applications -w     # every one Synced and Healthy, after 10 to 15 minutes
   kubectl get nodes -L karpenter.sh/capacity-type,node.kubernetes.io/instance-type
   ```

4. **The game's origin.** Once the ALB exists, the game's pods (which wait for this ConfigMap) start:

   ```bash
   alb="$(kubectl -n rarebit get ingress web -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
   kubectl -n rarebit create configmap game-origin --from-literal=origins="http://$alb"
   echo "http://$alb"
   ```

   With a domain, the origin is `https://<domain>`, and the domain's record points at this ALB first: `env.sh up` does both (The domain).

## Verify

```bash
curl -fsS "http://$alb/" | grep -q 'id="root"' && echo "web UI: ok"
make bots-image && docker run --rm rarebit-bots:dev synthetic --url "http://$alb" --origin "http://$alb" --timeout 300
```

- The bots' verdict is `ok`. Open `http://$alb` on a phone and play a round.
- **Postgres restored:** `kubectl -n rarebit exec rarebit-pg-1 -c postgres -- psql -d app -c 'select count(*) from <table>'` matches what it was before the last `down`.
- **Its backups:** `kubectl -n rarebit get backups` shows the first one `completed` within minutes of `up`.
- **Where alerts go:** `kubectl -n monitoring get externalsecret alertmanager-slack alertmanager-heartbeat` both `SecretSynced` (or `SecretDeleted` while a parameter doesn't exist), the heartbeat check "up" within a few minutes, and a test alert in Slack (`docs/runbooks/alerts.md` → Verify).
- **Grafana:** `kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 8092:80`, then http://127.0.0.1:8092 as `admin`, with `aws ssm get-parameter --name /rarebit/prod/grafana-admin-password --with-decryption --query Parameter.Value --output text`.
- **Argo CD:** `kubectl -n argocd port-forward svc/argocd-server 8091:80`, then http://127.0.0.1:8091 as `admin` (`argocd-initial-admin-secret`).
- **Argo CD's network** (ADR 0160): its eight policies, and nothing else reaching its server. Each line, then what it must show:

  ```bash
  kubectl -n argocd get networkpolicies -o name   # argocd-deny-all, -dns, -kubernetes-api, -public-https, -redis, -redis-clients, -repo-server, -repo-server-clients: none of the chart's
  kubectl -n argocd get applications              # every one Synced and Healthy: the repo server reached git and the charts, the controller the API
  kubectl -n argocd logs deploy/argocd-repo-server --since=15m | grep -c 'i/o timeout'   # 0
  # A pod elsewhere in the cluster, refused by the server (a port-forward, above, still opens the login page):
  kubectl -n rarebit exec deploy/game -- /nodejs/bin/node -e "fetch('http://argocd-server.argocd/healthz',{signal:AbortSignal.timeout(5000)}).then(r=>console.log(r.status),e=>console.log(e.name))"   # TimeoutError
  ```

  If a sync or a preview comment fails with `i/o timeout`, see Roll back or escalate.
- **Argo CD's sync accounts** (ADR 0156): each project syncs as its own account. Each line, then what it must show:

  ```bash
  kubectl -n argocd get configmap argocd-cm -o jsonpath='{.data.application\.sync\.impersonation\.enabled}{"\n"}'   # true
  kubectl -n argocd get serviceaccounts -o name | grep -c argocd-sync-   # 10: one per project but default
  kubectl -n argocd get applications              # every one Synced and Healthy, as its project's account
  kubectl auth can-i create clusterrolebindings --as=system:serviceaccount:argocd:argocd-sync-rarebit   # no
  kubectl auth can-i create deployments -n rarebit --as=system:serviceaccount:argocd:argocd-sync-rarebit   # yes
  ```

  If a sync fails with `Forbidden` and names `argocd-sync-<project>`, see Roll back or escalate.
- **NetworkPolicies are enforced** (ADR 0108). Each line, then what it must show:

  ```bash
  kubectl get nodes -o wide                    # KERNEL-VERSION 5.10 or later on every node
  kubectl -n kube-system get ds aws-node -o jsonpath='{.spec.template.spec.containers[*].name}{"\n"}'   # aws-node aws-eks-nodeagent
  kubectl get networkpolicies -A               # Alertmanager's, Argo CD's eight, Kyverno's egress, Loki's, Alloy's, the teardown trigger's, and the app namespace's thirteen (ADR 0174)
  kubectl get policyendpoints -A               # one or more per NetworkPolicy: the policies reached the nodes
  # The app namespace's own paths (ADR 0174), from the caller's pod: the game reaches Redis and the validator by their Services
  kubectl -n rarebit exec deploy/game -- /nodejs/bin/node -e "fetch('http://validator:8080/readyz',{signal:AbortSignal.timeout(5000)}).then(r=>console.log(r.status),e=>console.log(e.name))"   # 200
  kubectl -n rarebit get pods                  # game, validator, web, redis, canary and rarebit-pg-1 Ready; validator-migrate Completed
  kubectl -n rarebit get backups              # today's base backup completed: Postgres reached S3 through Pod Identity's agent
  # A pod no policy admits, refused (the request times out; before enforcement it printed 200):
  kubectl -n rarebit exec deploy/game -- /nodejs/bin/node -e "fetch('http://kube-prometheus-stack-alertmanager.monitoring:9093/-/ready',{signal:AbortSignal.timeout(5000)}).then(r=>console.log(r.status),e=>console.log(e.name))"   # TimeoutError
  # Grafana's pod, admitted (from its dashboard sidecar: Grafana's own image has no shell or HTTP tool, and the policy admits the pod):
  kubectl -n monitoring exec deploy/kube-prometheus-stack-grafana -c grafana-sc-dashboard -- python -c "import urllib.request;print(urllib.request.urlopen('http://kube-prometheus-stack-alertmanager:9093/-/ready',timeout=5).status)"   # 200
  # Prometheus, admitted (Watchdog arrives only through Prometheus):
  kubectl -n monitoring exec alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 alert query alertname=Watchdog   # one Watchdog
  # Kyverno, which may connect only to kube-dns and to private addresses on the API's ports: its policies compiled, its
  # webhook answers the API server (a server-side dry run goes through admission and creates nothing), and no call of
  # its timed out. The overrides make the pod pass the namespace's restricted Pod Security, which runs first and would
  # refuse it before Kyverno is asked. One dry run reaches one admission replica: run it a few times.
  kubectl get validatingpolicies                             # READY True for each
  kubectl -n rarebit run webhook-check --image=busybox:1.37 --restart=Never --dry-run=server --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"webhook-check","image":"busybox:1.37","securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'   # refused by Kyverno's webhook, vpol.validate.kyverno.svc-fail or -ignore (the image rules are in both, and either can answer first), with require-image-digest's and restrict-image-registries' messages; not a timeout
  # every controller's whole log since then (with a selector, kubectl logs shows only each pod's last 10 lines unless told otherwise)
  kubectl -n kyverno logs -l app.kubernetes.io/part-of=kyverno --all-containers --prefix --tail=-1 --since=15m | grep -c -e 'i/o timeout' -e 'dial tcp'   # 0
  # The paths no policy selects, still open: KEDA's metrics API (the API server calls it), the game's scaler
  kubectl get apiservice v1beta1.external.metrics.k8s.io   # AVAILABLE True
  kubectl -n rarebit get scaledobject game                 # READY True
  kubectl -n argocd get applications                       # every one Synced and Healthy
  ```

  And the bots' game through the ALB (above) is `ok`, and the ALB's targets are healthy: the ALB reaches the game and the web UI from the two public subnets, the paths the app namespace's policies allow. A pod no path names, refused: runbook `network-policies.md` → Verify (its `kubectl run` is a write in `rarebit`: rule 2). If a check fails, the add-on's node agent logs why: `kubectl -n kube-system logs ds/aws-node -c aws-eks-nodeagent`. To turn enforcement off again: `enableNetworkPolicy = "false"` in `infra/modules/eks`, then apply `prod/eks` (rule 2).
- **The link:** with a domain, `https://<domain>` (ADR 0125). `env.sh up` already checked the page, the redirect from HTTP and the HSTS header; by hand:

  ```bash
  curl -sI "https://$domain/" | grep -i '^strict-transport-security'   # max-age=86400
  curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' "http://$domain/"   # 301, to https://<domain>
  ```

  Without a domain, the link is the ALB's own address over plain HTTP: resume tokens and answers travel unencrypted, so share it only for testing.
- **The ALB belongs to the app namespace** (ADR 0175). Each line, then what it must show:

  ```bash
  kubectl get ingressclass alb -o jsonpath='{.spec.parameters.kind}/{.spec.parameters.name}{"\n"}'   # IngressClassParams/alb
  kubectl get ingressclassparams alb -o jsonpath='{.spec.namespaceSelector.matchLabels}{" "}{.spec.group.name}{"\n"}'   # {"kubernetes.io/metadata.name":"rarebit"} rarebit
  kubectl -n rarebit get ingress                                     # game and web, each with the ALB's address
  ```

  Outside `rarebit`, the API server refuses an Ingress for the ALB (`platform/policies/alb-ingress-fence.yaml`): with class `alb`, with the old `kubernetes.io/ingress.class: alb` annotation, with any `alb.ingress.kubernetes.io/` annotation, or with the controller's finalizers. Server-side dry runs change nothing; each must be refused with the fence's message (`ValidatingAdmissionPolicy 'alb-ingress-fence' … denied request`):

  ```bash
  kubectl get validatingadmissionpolicybinding alb-ingress-fence -o jsonpath='{.spec.validationActions}{"\n"}'   # ["Deny"]
  kubectl get deploy -n aws-load-balancer-controller aws-load-balancer-controller -o jsonpath='{.spec.template.spec.containers[0].args}' | tr ',' '\n' | grep ingress-class-annotation   # --disable-ingress-class-annotation=true
  kubectl -n default create ingress group-probe --class=alb --rule='/probe=web:8080' --dry-run=server -o name                    # refused: class alb
  kubectl -n default create ingress group-probe --rule='/probe=web:8080' --annotation=kubernetes.io/ingress.class=alb --dry-run=server -o name   # refused: the old annotation
  kubectl -n default create ingress group-probe --rule='/probe=web:8080' --annotation=alb.ingress.kubernetes.io/group.name=rarebit --dry-run=server -o name   # refused: the controller's annotation
  printf '%s\n' 'apiVersion: networking.k8s.io/v1' 'kind: Ingress' 'metadata: {name: group-probe, namespace: default, finalizers: [group.ingress.k8s.aws/rarebit]}' \
    'spec: {defaultBackend: {service: {name: web, port: {number: 8080}}}}' | kubectl create -f - --dry-run=server -o name    # refused: the group's finalizer
  printf '%s\n' 'apiVersion: networking.k8s.io/v1' 'kind: Ingress' 'metadata: {name: group-probe, namespace: default, deletionTimestamp: "2026-01-01T00:00:00Z"}' \
    'spec: {ingressClassName: alb, defaultBackend: {service: {name: web, port: {number: 8080}}}}' | kubectl create -f - --dry-run=server -o name   # refused: a create can't claim to be deleting
  kubectl -n rarebit create ingress group-probe --class=alb --rule='/probe=web:8080' --dry-run=server -o name                    # ingress.networking.k8s.io/group-probe (admitted: dry run)
  ```

  The fence also covers the status subresource, whose writes can change an Ingress's annotations and finalizers. Checking that takes an Ingress that exists outside `rarebit`, so it's a write (a person runs it, rule 2): `kubectl -n default create ingress status-probe --rule='/p=web:8080'`, then `kubectl -n default patch ingress status-probe --subresource=status --type=merge -p '{"metadata":{"finalizers":["group.ingress.k8s.aws/rarebit"]}}' --dry-run=server -o name` must be refused, then `kubectl -n default delete ingress status-probe`.

  Behind the fence, the class's parameters are the controller's own check: an Ingress of class `alb` outside `rarebit` that got in anyway is skipped, with no event, and gets no address. To clear a foreign Ingress that carries the ALB's finalizer (one written before the fence), delete it first, then remove the finalizer: the fence skips an Ingress being deleted, while an update that keeps its class or the controller's annotations is refused.
- **The nightly trigger** (ADR 0118): `kubectl -n teardown-trigger get externalsecret teardown-trigger-app` shows `SecretSynced` (or `SecretDeleted` before the trigger is set up), and `kubectl -n teardown-trigger get cronjob` shows `teardown-trigger` (not suspended) and `teardown-trigger-check` (suspended). To prove the App works without taking prod down, run the check (a write in prod: a person runs it, rule 2):

  ```bash
  kubectl -n teardown-trigger create job check-$(date +%s) --from=cronjob/teardown-trigger-check
  kubectl -n teardown-trigger logs -f job/check-<the number it printed>   # ready: the App can start teardown.yml on main (check only, nothing started)
  kubectl -n teardown-trigger delete job check-<the number>
  ```
- **The teardown's rights in the cluster** (ADR 0151): `kubectl -n argocd get application teardown-access` shows `Synced` and `Healthy`. Without it, tonight's teardown gets `Forbidden` at its first `kubectl` call (Roll back or escalate). Its group can't read any Secret or exec into a pod; each line must print `no`:

  ```bash
  kubectl auth can-i get secrets -n rarebit --as=check --as-group=rarebit-teardown
  kubectl auth can-i update secrets -n argocd --as=check --as-group=rarebit-teardown
  kubectl auth can-i create pods/exec -n argocd --as=check --as-group=rarebit-teardown
  ```

## The nightly trigger

Prod starts its own teardown at 21:17 UTC (ADR 0118): the CronJob `teardown-trigger` runs `teardown.yml` on `main` as the GitHub App `rarebit-teardown-trigger`. Without the App's ID and key in SSM, it fails every night and only GitHub's own schedule is left. Set it up once (all of it by a person; it costs nothing):

1. **The App,** in the organization's settings → Developer settings → GitHub Apps → New GitHub App:
   - name `rarebit-teardown-trigger`, homepage the repository's URL, **Webhook: off**;
   - **Repository permissions: Actions → Read and write.** Nothing else (Metadata: read comes with it);
   - "Where can this GitHub App be installed?": **Only on this account**. Create it, note its **App ID** (not the Client ID), then **Generate a private key**: a `.pem` file downloads;
   - **Install App** → only select repositories → `rarebit`.
2. **Let the unit be private, then write the parameters** (in WSL, from the repo root; the App ID and key reach only SSM, never the plan or the state):

   ```bash
   cd infra/live/_global/github-oidc && terragrunt apply && cd -     # _global/teardown-trigger joins the private units
   cd infra/live/_global/teardown-trigger
   read -rs "TF_VAR_app_id?App ID: " && echo && export TF_VAR_app_id     # zsh; in bash: read -rsp 'App ID: ' TF_VAR_app_id
   export TF_VAR_private_key="$(cat /mnt/c/Users/<you>/Downloads/rarebit-teardown-trigger.*.private-key.pem)"
   terragrunt apply                                                   # 2 to add
   unset TF_VAR_app_id TF_VAR_private_key && cd -
   ```

   Then delete the `.pem` file: SSM holds the key now, and GitHub can make another.
3. **Check it** at the next `up` (Verify: The nightly trigger).

**If the key leaked,** in this order (it can start, cancel and disable this repository's workflows, ADR 0118):
1. Suspend the App's installation (the organization's settings → GitHub Apps → `rarebit-teardown-trigger` → Configure → Suspend): its key and every token already made stop working at once.
2. Delete the leaked key in the App's settings, then generate a new one.
3. Raise `private_key_version` in `infra/live/_global/teardown-trigger/terragrunt.hcl` by one (a pull request), and apply as in step 2 with the new file.
4. Check that the App's settings list exactly one key, whose fingerprint is the new file's: `openssl rsa -in <file>.pem -pubout -outform DER | openssl dgst -sha256 -binary | openssl base64` prints what GitHub shows after `SHA256:`. Then delete the file, unsuspend the installation, and look through the Actions tab for runs the key started.

**Yearly,** with nothing leaked: generate a new key, raise the version and apply as above, then delete the old key in the App's settings. A running cluster picks the new key up within the hour; the check under Verify proves it.

**Turn it off:** suspend the App's installation; the nightly Job then fails (`KubeJobFailed`), and only GitHub's schedule is left.

**Outside 21:00 to 02:59 UTC** a teardown that isn't forced leaves prod up ("outside the nightly window"): a late scheduled run can't take prod down mid-session (ADR 0118). To take prod down at another time from CI, run it with `force`.

## The domain

**Prod has no domain today** (ADR 0186): players open the ALB's own address over plain HTTP, and `env.sh` reads and changes no DNS record. The rest of this section is for giving it one again.

Two values in `infra/live/_global/shared.hcl`:
- `domain`: the hosted zone and the certificate (`_global/dns`), and the standby page;
- `prod_domain`: empty, or the same name. With it, prod answers for the domain: the cluster's `rarebit/domain` (`prod/gitops`, only once the certificate is issued), the Ingresses' host with HTTPS, the redirect and HSTS (the shared chart), the record and the game's origin (`env.sh up`), and the teardown role's right to delete that record (`_global/github-oidc`).

Set it only when nothing else answers for the domain: `up` stops if it finds an A record it didn't write. Set it up once, by a person (rule 2):

1. **The domain,** from any registrar that lets you set its name servers. It costs the registrar's yearly price; the hosted zone is $0.50 a month, and the certificate is free (`docs/cost.md`).
2. **Set both in a pull request, and apply the zone from that pull request's branch, before it merges.** Once main names prod's domain, every `up` looks for its issued certificate (`prod/gitops`) and stops without it. Nothing in CI checks this: `prod/gitops` keeps private state, so pull requests don't plan it (ADR 0042). So the certificate is issued first, and the merge comes after. In WSL, from the repo root of a checkout of the branch (a fresh clone has no `.mise.local.toml`: `export RAREBIT_AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"` first):

   ```bash
   cd infra/live/_global/dns
   terragrunt apply                     # 5 to add: the zone, the certificate, CAA, the validation record (twice)
   terragrunt output -json name_servers # the zone's four name servers
   cd -
   ```

3. **At the registrar,** replace the domain's name servers with those four (custom DNS). Leave every other setting.
4. **Wait for the certificate.** ACM checks the validation record until it resolves: usually minutes after the registrar's change, at most a few hours. It gives up after 72 hours, and the certificate stays failed: replace it with `terragrunt apply -replace='aws_acm_certificate.this[0]'` in `_global/dns`.

   ```bash
   dig +short NS <domain>                                                     # the four name servers
   aws acm list-certificates --certificate-statuses ISSUED --query "CertificateSummaryList[].DomainName"   # the domain
   ```

5. **Merge the pull request,** once the certificate is `ISSUED` (step 4), and apply `_global/github-oidc` while prod is down.
6. **The next `up`** names the domain on the cluster, the controller adds the HTTPS listener with the certificate it finds by the host, and `env.sh` points the domain at the ALB and checks it. Prod already up: run `env.sh up` again (it applies `gitops` and continues from there). The web Ingress takes the domain only once Argo CD has synced it, a few seconds after `gitops` returns, so `env.sh` waits for that ("waiting for Argo CD to give the web Ingress its host") before it points the domain. After 10 min it stops and says what the Ingress names instead: look at the `web` Application in Argo CD.

**Right after the move,** some resolvers still answer the registrar's old (parking) address until its TTL runs out, minutes to hours. Because `.app` and HSTS force HTTPS, the browser doesn't show the parking page; it fails at TLS instead: Firefox shows `SSL_ERROR_UNRECOGNIZED_NAME_ALERT`, Chrome a certificate error. Compare `nslookup <domain> 1.1.1.1` and `nslookup <domain> 8.8.8.8` with the ALB's addresses. Cloudflare (Firefox's default DNS over HTTPS) and Google let anyone drop their copy: https://one.one.one.one/purge-cache/ and https://dns.google/cache (record type A). Then clear the browser's own DNS cache: `about:networking#dns` in Firefox, `chrome://net-internals/#dns` in Chrome or Edge.

**Between a `down` and the next `up`,** prod's domain shows the standby page (ADR 0161): a static Hebrew page that says the game will be back, served by CloudFront from a private bucket (`_global/standby-page`). The domain's A records are a failover pair: the SECONDARY to the page is Terraform's, and the PRIMARY to the ALB is `env.sh`'s. `up` writes the PRIMARY (set `prod`) with `EvaluateTargetHealth`, so the page shows until the game's targets are healthy, and `down` deletes it once the ALB is gone. Only the SECONDARY is left, and Route 53 answers with it.

### The standby page

Set it up once, by a person (rule 2), after `_global/dns`. It costs nothing by the hour: CloudFront's free tier, cents of S3 (`docs/cost.md`).

1. **The old simple record goes first.** Before ADR 0161, `up` wrote a simple A record to the ALB, and a simple record and failover records can't share a name and type, so the unit's apply would fail on it. With prod down, `down` deletes it and nothing else: every unit is already destroyed, so it only checks the locks and the leftovers. In WSL, from the repo root, after `aws login --profile rarebit`:

   ```bash
   bash platform/env.sh down --yes   # "deleted <domain>'s record to prod", "prod is down"
   ```

   An `up` deletes it too, in the batch that writes the PRIMARY. By hand instead: print the record, then delete it with exactly what was printed:

   ```bash
   zone="$(aws route53 list-hosted-zones-by-name --dns-name <domain>. --max-items 5 --query "HostedZones[?Name=='<domain>.' && Config.PrivateZone==\`false\`] | [0].Id" --output text)"
   aws route53 list-resource-record-sets --hosted-zone-id "$zone" --query "ResourceRecordSets[?Name=='<domain>.' && Type=='A']"
   aws route53 change-resource-record-sets --hosted-zone-id "$zone" \
     --change-batch '{"Changes":[{"Action":"DELETE","ResourceRecordSet":<the record printed above>}]}'
   ```

2. **The CI roles, then the page.** `_global/github-oidc` gives the nightly teardown the right to delete the domain's A records, and lets pull request plans read the page's files:

   ```bash
   cd infra/live/_global/github-oidc && terragrunt apply && cd -   # 2 to change: the tf_plan and teardown roles' inline policies
   cd infra/live/_global/standby-page && terragrunt apply && cd -  # 15 to add; 5 to 10 min, most of it CloudFront deploying
   ```

   The apply waits for the page's certificate (us-east-1) to be issued: minutes, through the validation record that is normally already in the zone.

3. **Check it, read-only:**

   ```bash
   dig +short <domain>                      # CloudFront's addresses while prod is down (not the ALB's)
   curl -sI https://<domain>                # HTTP/2 200; via: … (CloudFront); cache-control: no-store; strict-transport-security: max-age=86400
   curl -s https://<domain>/any/path | grep -c 'lang="he"'   # 1: every path shows the page
   ```

**Changing the page:** edit `infra/live/_global/standby-page/page/`, look at it locally (any static server), and apply the unit. The edge keeps each file 5 minutes, so it shows everywhere within 5 minutes; sooner with `aws cloudfront create-invalidation --distribution-id <terragrunt output distribution_id> --paths '/*'` (rule 2).

**The domain shows the page while prod is up:** Route 53 finds the ALB unhealthy. That happens when any of its target groups has no healthy target, and AWS also counts a target group with no targets at all. Look at each one; the domain comes back by itself within a minute of the targets turning healthy:

```bash
aws elbv2 describe-target-groups --query "TargetGroups[?starts_with(TargetGroupName, 'k8s-')].[TargetGroupName,TargetGroupArn]" --output text
aws elbv2 describe-target-health --target-group-arn <arn>   # at least one "healthy" in each group
```

Right after an `up`, a browser may keep the page for a minute or so: DNS answers live 60 seconds, and a browser reuses its open connection to CloudFront. A new tab, or a wait, is enough.

**HSTS** starts at one day (`max-age=86400`, #45): browsers that visited refuse plain HTTP to the domain for a day. Raise it in `deploy/charts/service/templates/ingress.yaml` once the domain has settled; `includeSubDomains` once the domain's other names are known, and never `preload` without a decision (it can't be taken back quickly).

**Another domain:** Terraform refuses to replace the zone (`prevent_destroy`), because the registrar points at its name servers. So the old zone goes first, once nobody is sent to it ([aws-on-demand.md](aws-on-demand.md) → Destroy one unit alone). Then set the new domain in `shared.hcl`, and apply `_global/dns` and `_global/standby-page`.

**No domain again:** take prod down first, so `down` deletes its record. Then empty `prod_domain`: at the next `up` the Ingresses have no host and no HTTPS listener, and the game's origin is the ALB's address. `domain` stays until the zone is destroyed ([aws-on-demand.md](aws-on-demand.md) → Empty the account).

## Tear down

The order matters. The LB controller made the ALB, its target groups and security groups; the EBS CSI driver made Postgres's volume; Karpenter made its nodes and their instance profile. All of them are outside Terraform, so they go while their controllers still run, before the cluster and the VPC. Since ADR 0058, deleting Argo CD's Applications leaves the workloads running, so the teardown deletes them itself.

1. **Argo CD stops, then the services go by label** (the shared chart's objects, of every kind the `rarebit` project allows), and with their Ingresses the ALB. CloudNativePG's own objects stay, so its backup still has its role:

   ```bash
   kubectl -n argocd scale statefulset argocd-application-controller --replicas=0
   kubectl -n argocd scale deployment argocd-applicationset-controller --replicas=0
   # ScaledObjects first (ADR 0101): KEDA holds each with a finalizer; if it is still there after 2 minutes, KEDA is down: clear it
   kubectl -n rarebit delete scaledobject -l app.kubernetes.io/part-of=rarebit,app.kubernetes.io/managed-by=Helm --wait=false
   kubectl -n rarebit wait scaledobject -l app.kubernetes.io/part-of=rarebit,app.kubernetes.io/managed-by=Helm --for=delete --timeout=2m ||
     kubectl -n rarebit patch scaledobject game --type=merge -p '{"metadata":{"finalizers":null}}'
   kubectl -n rarebit delete deployment,job,service,serviceaccount,ingress,poddisruptionbudget,servicemonitor -l app.kubernetes.io/part-of=rarebit,app.kubernetes.io/managed-by=Helm --wait
   ```

   `platform/env.sh down` does the same, and leaves out a kind whose CRD the cluster doesn't serve.

2. **Postgres's last backup** (ADR 0073), now that nothing writes, and wait for `completed`:

   ```bash
   kubectl -n rarebit apply -f - <<'EOF'
   apiVersion: postgresql.cnpg.io/v1
   kind: Backup
   metadata:
     name: before-down
     namespace: rarebit
   spec:
     method: barmanObjectStore
     cluster:
       name: rarebit-pg
   EOF
   kubectl -n rarebit get backup before-down -w
   ```

3. **Wait until the ALB, its target groups and security groups, Postgres's volume and Karpenter's nodes are gone.** Each command must print nothing; run them again until they do:

   ```bash
   aws elbv2 describe-load-balancers --region eu-central-1 --query "LoadBalancers[?starts_with(LoadBalancerName, 'k8s-rarebit')].LoadBalancerName" --output text
   aws elbv2 describe-target-groups --region eu-central-1 --query "TargetGroups[?starts_with(TargetGroupName, 'k8s-')].TargetGroupName" --output text
   aws ec2 describe-security-groups --region eu-central-1 --filters Name=tag:elbv2.k8s.aws/cluster,Values=rarebit-prod --query 'SecurityGroups[].GroupId' --output text
   kubectl -n rarebit delete cluster.postgresql.cnpg.io rarebit-pg --wait && kubectl get pv -o name
   kubectl delete nodepools --all --wait && kubectl get nodeclaims -o name
   kubectl delete ec2nodeclasses --all --wait
   ```

   By hand, only if one is stuck: `aws elbv2 delete-load-balancer --load-balancer-arn <arn>`, then the target groups, then the security groups; `aws ec2 terminate-instances --instance-ids <id>` for a Karpenter instance. Each deletes something: a person runs it (rule 2).

   **The domain** (ADR 0161), only when `prod_domain` is set: with the ALB gone, `env.sh down` deletes the domain's PRIMARY record to it, so the standby page answers alone. If that fails, `down` warns and goes on: prod still goes down. Delete it by hand later, as in The domain → The standby page, step 1 (the record with `"Failover": "PRIMARY"`). Until then players may get an error instead of the page, because AWS doesn't document how Route 53 treats an alias to a deleted ALB. In CI the teardown role may delete only the domain's A records; a "not authorized" there means `_global/github-oidc` hasn't been applied since ADR 0161.

4. **Terraform, in reverse:**

   ```bash
   cd infra/live/prod/gitops && terragrunt destroy && cd -
   cd infra/live/prod/eks && terragrunt destroy && cd -
   cd infra/live/prod/network && terragrunt destroy && cd -
   ```

   If one fails with `… is a dependency of … but detected no outputs`, the unit it depends on is already destroyed, or its destroy was cut off. Count what the unit's own state still lists, read-only: `0` means it's destroyed too, so skip it and go on with the next one:

   ```bash
   aws s3 cp "s3://rarebit-tfstate-$RAREBIT_AWS_ACCOUNT_ID-eu-central-1/prod/<unit>/terraform.tfstate" - |
     jq '[.resources[] | select(.mode == "managed")] | length'
   ```

5. **Leak check.** `bash platform/env.sh status` lists everything that bills by the hour: every line must be `none`. If one isn't:
   - **a cluster or a VPC:** run its `destroy` again; Terraform still knows it;
   - **a load balancer, target group, instance, volume or address:** step 3's commands by hand, or `aws ec2 release-address --allocation-id <id>`.

## Roll back or escalate

- **A release that breaks:** revert its commit on main (or the promotion's `image-tags.yaml` change); Argo CD rolls back within a minute or two.
- **The page loads but the game stays on "connecting" (מתחברים…):** the ALB has no game pod to send `/socket.io` to.
  - **Confirm:**
    - `curl -s -o /dev/null -w '%{http_code}\n' -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H "Sec-WebSocket-Key: $(head -c16 /dev/urandom | base64)" "http://$alb/socket.io/?EIO=4&transport=websocket"` prints `503` (healthy: `101`).
    - `aws elbv2 describe-target-health --target-group-arn <arn>` lists no targets. The ARN is in `kubectl -n rarebit get targetgroupbindings -o wide`.
  - **If the controller's log shows `x509: certificate signed by unknown authority`** (`kubectl -n aws-load-balancer-controller logs deploy/aws-load-balancer-controller | grep x509`): its webhook's CA and its serving certificate came from two different renders of its chart (ADR 0124, postmortem 2026-12-08). Compare the two CAs:

    ```bash
    kubectl -n aws-load-balancer-controller get secret aws-load-balancer-tls -o jsonpath='{.data.ca\.crt}' | base64 -d | openssl x509 -noout -fingerprint -sha256
    kubectl get mutatingwebhookconfiguration aws-load-balancer-webhook -o jsonpath='{.webhooks[0].clientConfig.caBundle}' | base64 -d | openssl x509 -noout -fingerprint -sha256
    ```

  - **If they differ, repair it** (writes in prod: a person runs them, rule 2):
    1. Delete the three objects in one command, and Argo CD recreates them from one render within a minute or two:

       ```bash
       kubectl -n aws-load-balancer-controller delete secret/aws-load-balancer-tls mutatingwebhookconfiguration/aws-load-balancer-webhook validatingwebhookconfiguration/aws-load-balancer-webhook
       ```

    2. Run the two fingerprints again until they match.
    3. Restart the controller so it serves the new certificate:

       ```bash
       kubectl -n aws-load-balancer-controller rollout restart deployment/aws-load-balancer-controller
       ```

    Within a minute the target group shows the game's pods `healthy`, and the handshake prints `101`.
- **Argo CD can't reach something** (ADR 0160): a sync fails with `dial tcp …: i/o timeout` or `context deadline exceeded` in the repo server's or a controller's log (`kubectl -n argocd logs deploy/argocd-repo-server --since=15m`), or a preview gets no comment. Its NetworkPolicies miss that path.
  - **Fix:** add the rule to `extraObjects` in `deploy/argocd/values.yaml` and to the list `deploy/test/render.sh` checks, then `make kind-up` to prove it. It reaches prod at the next `up`, or when you apply `infra/live/prod/gitops` (rule 2).
  - **Stopgap** (a write in prod: a person runs it, rule 2): `kubectl -n argocd delete networkpolicy --all`. Every policy has to go: `argocd-dns` alone still closes every pod's egress. The next bootstrap puts them back.
- **A sync is Forbidden for its project's account** (ADR 0156): an Application stays OutOfSync, and its sync's message says `… is forbidden: User "system:serviceaccount:argocd:argocd-sync-<project>" cannot …`. That project's role lacks a kind, or a role's name for bind or escalate. Other projects keep syncing.
  - **Fix:** add it to that project's role in `extraObjects` of `deploy/argocd/values.yaml`. `make deploy` (`deploy/test/sync-accounts.sh`) names what each project's renders hold and its role lacks, then `make kind-up` proves it. It reaches prod at the next `up`, or when you apply `infra/live/prod/gitops` (rule 2).
  - **Stopgap** (a write in prod: a person runs it, rule 2): `kubectl -n argocd patch configmap argocd-cm --type merge -p '{"data":{"application.sync.impersonation.enabled":"false"}}'`. Every project then syncs as the controller again, at its next retry (or `argocd app sync`). The next bootstrap turns impersonation back on.
- **A destroy stuck on the VPC:** find what's left with `aws ec2 describe-network-interfaces --filters Name=vpc-id,Values=<vpc>`. It's usually an ALB's, a Karpenter instance's or the NAT instance's interface. Delete its owner, not the interface, then destroy again.
- **The nightly teardown failed half way:** its run's log names the step; prod is partly down and may still bill. Run `bash platform/env.sh down` from your machine, which picks up where it stopped.
  - **To find out why:** the log prints Terraform's first error lines. A call the teardown role was refused shows in CloudTrail under the run's session name: `aws cloudtrail lookup-events --lookup-attributes AttributeKey=Username,AttributeValue=gha-<run id>-teardown --start-time <when the step began>`, then look for `"errorCode": "AccessDenied"`. A call EKS makes on the role's behalf shows `invokedBy: AWS Internal`.
  - **Fix the role or the resource, not the run:** the role only removes and never passes a role (ADR 0075). If a destroy needs more than that, change how the resource is deleted, as the EBS CSI add-on's `preserve = false` does (postmortem 2026-12-01).
  - **`AccessDenied` on an IAM delete:** the role removes only IAM roles, policies and instance profiles named `rarebit-prod-…` (and Karpenter's, under `/karpenter/eu-central-1/rarebit-prod/`), each tagged `Env=prod` (ADR 0109). Name a new IAM resource for prod `<name>-…` in its module; meanwhile, delete it from your machine and run `down` again.
  - **`AccessDenied` on any other delete:** the role deletes only what carries `Env=prod` (ADR 0151): EC2, Auto Scaling, EventBridge, SQS, SSM, and `rarebit-prod`'s own EKS objects. Two exceptions don't need the tag: the network interfaces the VPC CNI leaves behind, and the EBS CSI add-on's Pod Identity association. Find the resource in the event's `requestParameters` and read its tags (`aws ec2 describe-tags --filters Name=resource-id,Values=<id>`, or the service's own `list-tags-for-resource`). A resource without the tag was made outside the provider's `default_tags`: tag it in its module (an Auto Scaling group takes tags only from its own `tag` blocks, so pass them in, as `infra/modules/network` does for the NAT instance's). Meanwhile, delete it from your machine and run `down` again.
  - **`Forbidden` from `kubectl`** (`… is forbidden: User "…" cannot …`): in the cluster the role has only the rights of the group `rarebit-teardown`, from the add-on `teardown-access` (`deploy/platform/teardown-access`, ADR 0151), not cluster admin. Either the add-on never synced (`kubectl -n argocd get application teardown-access`: an `up` whose Argo CD never got healthy), or the teardown now deletes something the RBAC doesn't name, which `make deploy` should have caught. Run `bash platform/env.sh down` from your machine (your own access entry is cluster admin), then add the missing rule to `deploy/platform/teardown-access` in a pull request. Don't widen the group to cluster admin: it would read every Secret in prod.

## Prevention

- `platform/env.sh` runs these steps in this order, with the waits and the leak check (ADR 0049); `plat env up` and `plat env down` call it.
- **The nightly teardown** (`.github/workflows/teardown.yml`, ADR 0075) runs `down --yes` at 21:17 UTC while the repository variable `AWS_ENABLED` is `true` (ADR 0186). Otherwise GitHub's schedule does nothing, and a run that prod's CronJob or a person started fails and opens an issue. Prod starts it itself: the CronJob `teardown-trigger` (namespace `teardown-trigger`, ADR 0118) runs the workflow at that time through the `rarebit-teardown-trigger` GitHub App. GitHub's own schedule for it stays too, but it skips most nights. To keep prod up past that, set the repository variable before then, with a time it may go after:

  ```bash
  gh variable set KEEP_ALIVE_UNTIL --body 2026-12-01T18:00Z
  gh variable delete KEEP_ALIVE_UNTIL     # when you're done
  ```

  To take it down now from CI: `gh workflow run teardown.yml -f force=true` (rule 2: a person runs it).
- **Its rights** (ADRs 0109, 0151): in AWS, the role `gha-teardown` deletes only what is tagged `Env=prod`, IAM only by the name `rarebit-prod-…`, and EKS only `rarebit-prod`'s objects, with two exceptions named in `infra/modules/github-oidc`. In the cluster, its access entry puts it in the Kubernetes group `rarebit-teardown`, whose RBAC (`deploy/platform/teardown-access`) allows `env.sh down`'s calls and nothing else: no Secret, no exec. Argo CD isn't uninstalled: `env.sh` takes the gitops unit's two Helm releases out of its state before the unit's destroy, and Argo CD goes with the cluster. `make deploy` checks the RBAC against `env.sh` both ways.
- **Change the role's policy (`_global/github-oidc`) only while prod is down.** A resource made under the old policy may lack the tag the new one needs (before ADR 0151, the NAT instance's Auto Scaling group had none), and the next teardown would stop at it. The next `up` makes everything with the tags.
