# Runbook: the local kind cluster and Argo CD

- **Alert(s):** none; a local environment
- **Service:** every service in `deploy/apps`, on a kind cluster on this machine (ADRs 0051, 0052)
- **Severity:** ticket
- **Last fired on purpose:** not yet

## What it means

`make kind-up` (`deploy/kind/kind.sh up`) builds a local Kubernetes environment where Argo CD deploys everything from git:

1. a registry container, `kind-registry`, on 127.0.0.1:5001;
2. a kind cluster, `rarebit`: one control plane and two workers, Kubernetes 1.37 (`deploy/kind/cluster.yaml`);
3. the image of every service in `deploy/apps` that runs one of ours (`ci/services.sh`: today the validator, game and web), built from your checkout and pushed to that registry as `local-<sha7>` (with `-dirty` when the working tree has changes);
4. Argo CD, the only thing installed by hand (`deploy/argocd/values.yaml`);
5. the `rarebit` and `monitoring` namespaces, the Redis password and Grafana's admin password;
6. this cluster's settings for Argo CD: the Secret `in-cluster` in `argocd`, with the branch to deploy and the images just built;
7. the root Application, at your branch.

From then on, Argo CD syncs from GitHub:

- `deploy/argocd/apps/`;
- the add-ons in `deploy/envs/kind/platform/`: Traefik, CloudNativePG, the namespace and Postgres, kube-prometheus-stack (Prometheus and Grafana) and its dashboards, and Kyverno and its policies;
- every service in `deploy/apps/`.

`up` waits until every Application is Synced and Healthy. Then the game is at <http://127.0.0.1:8090>. From nothing it took 8 min 7 s on 2026-11-29, with the image builds cached: about 3 min to the root Application, then 5 min of Argo CD syncing.

It changes Docker on this machine only, never AWS, and costs nothing. `make kind-down` deletes the cluster and the registry.

Day to day:

| You want to | Do |
|---|---|
| Deploy a change to `deploy/` | Commit and push. Argo CD looks at git every 60 s, plus up to 30 s jitter; **Refresh** in the UI looks now. |
| Deploy a change to app code | `make kind-up` again. It rebuilds the images and writes their new digests on the cluster Secret, and Argo CD rolls out what changed. |
| Play | <http://127.0.0.1:8090>, or `make kind-smoke`: bots play a full game through Traefik. |
| See Argo CD | `kubectl --context kind-rarebit -n argocd port-forward svc/argocd-server 8091:80`, then <http://127.0.0.1:8091> as `admin`, with the password `up` prints the command for. |
| See the metrics | `kubectl --context kind-rarebit -n monitoring port-forward svc/kube-prometheus-stack-grafana 8092:80`, then <http://127.0.0.1:8092> as `admin` (the password command is in `up`'s last lines). The "Game overview" and "Product" dashboards are under **Dashboards** (ADRs 0055, 0141). |
| See what breaks a policy | `kubectl --context kind-rarebit -n rarebit get policyreport`, then `-o yaml` on one for each pod's result per policy. Most policies only report (ADR 0054); the two image rules refuse a pod (ADR 0162), whose controller's events then say why. |
| Deploy another branch | `KIND_REVISION=<branch> make kind-up`. It must exist on GitHub. |
| See pull requests' previews | Set the previews GitHub App's settings in `.mise.local.toml` and keep `aws login` current; `make kind-up` then starts the ECR mirror and the cluster takes previews, at `http://pr-<n>.preview.localhost:8090` ([previews.md](previews.md), ADR 0085). Run `up` again within 12 hours to renew the mirror's ECR token. |
| Change `deploy/argocd/root.yaml` | `make kind-up` again: the bootstrap applies the root, and Argo CD syncs only what's under it (`deploy/argocd/apps/`). |
| Take a service offline now | Set `ingress.enabled: false` in its `deploy/envs/<env>/<service>/values.yaml`, and push: its Application prunes the Ingress. Removing its folder wouldn't: the workloads keep running and serving (ADR 0058). |
| Remove a service | Delete its folder in `deploy/apps/` (and `deploy/envs/<env>/<service>/`), and push. Its Application goes, but what it deployed keeps running, and shows as orphaned on the other services' Applications (ADR 0058). Once `kubectl --context kind-rarebit -n argocd get application <service>` says `NotFound`, list what's left, then delete it: `kubectl --context kind-rarebit -n rarebit get scaledobject,deployment,job,service,ingress,serviceaccount,poddisruptionbudget,servicemonitor -l app.kubernetes.io/name=<service>,app.kubernetes.io/instance=<service>,app.kubernetes.io/part-of=rarebit`, then the same with `delete scaledobject,deployment,job,service,ingress,serviceaccount,poddisruptionbudget,servicemonitor -l app.kubernetes.io/name=<service>,app.kubernetes.io/instance=<service>,app.kubernetes.io/part-of=rarebit` in place of `get …`. The render test keeps that list of kinds in step with the `rarebit` project's. |
| Rename a service | A removal and an addition: the new folder deploys next to the old service, which keeps running and can still take its paths until it's removed as above. |

## Impact on players

None: no player uses kind. It's where changes to `deploy/` are tried before prod, and where the drills run.

## Diagnose (first 5 minutes)

All read-only:

1. Which Applications aren't Synced and Healthy:

   ```bash
   kubectl --context kind-rarebit -n argocd get applications
   ```

2. Why, for one of them: its conditions and the last sync's result.

   ```bash
   kubectl --context kind-rarebit -n argocd get application <name> -o jsonpath='{.status.conditions}{"\n"}{.status.operationState.message}{"\n"}'
   ```

3. The pods and events in the app namespace:

   ```bash
   kubectl --context kind-rarebit -n rarebit get pods
   kubectl --context kind-rarebit -n rarebit get events --sort-by=.lastTimestamp | tail -20
   ```

4. What the ApplicationSets generated, or why they couldn't:

   ```bash
   kubectl --context kind-rarebit -n argocd get applicationset platform services -o jsonpath='{range .items[*]}{.metadata.name}: {.status.conditions}{"\n"}{end}'
   ```

5. What this cluster tells Argo CD:

   ```bash
   kubectl --context kind-rarebit -n argocd get secret in-cluster -o jsonpath='{.metadata.annotations}{"\n"}'
   ```

What the usual messages mean:

| What you see | Cause | Fix |
|---|---|---|
| `origin has no branch <name>` from `up` | Argo CD reads git from GitHub, and the branch isn't there | push it, or set `KIND_REVISION` |
| `note: origin/<branch> is at …` from `up` | Commits not pushed yet: Argo CD deploys GitHub's version, with images from your checkout | push, and Argo CD catches up within 90 s |
| `postgres`: `the server could not find the requested resource` in its first minute | Its kind comes from CloudNativePG's CRD, not installed yet | none: it retries, and syncs once `cloudnative-pg` is in |
| `validator-migrate` Progressing for a few minutes | Its pod waits for Postgres, logging `the database doesn't accept connections yet; trying again` (up to 10 min, `VALIDATOR_MIGRATE_DB_WAIT`) | none, unless it ends Degraded: then its pod's logs |
| A pod in `ImagePullBackOff` for `localhost:5001/…` | The registry isn't on kind's network, or the image wasn't pushed | `make kind-up` again: it reconnects the registry and pushes the images |
| `ApplicationSet` condition `ErrorOccurred` with `map has no entry for key`, or `the cluster Secret has no rarebit/revision annotation` | An add-on file misses a field the template reads (`missingkey=error`), or the cluster Secret has no branch to deploy. Until it's fixed, the set changes no Application | the field in the file, or `make kind-up` again, which writes the Secret |
| `is not permitted in project` | A resource kind, source or namespace outside its AppProject (`deploy/argocd/apps/projects.yaml`) | add it to the project, in review, if it belongs there |
| An Application `OutOfSync` with its last sync `Failed`, and no new attempt | It used up its 10 retries (about 20 min), and Argo CD doesn't retry the same commit on its own | fix the cause and push: while it's still retrying, the next try takes the new commit (ADR 0060). Once it has given up, start a sync (Fix, below) |
| `validator-migrate` Degraded, its Job `Failed` | Postgres didn't answer within the 10-minute wait, or a real failure used the Job's 6 tries (the cause is in `kubectl --context kind-rarebit -n rarebit logs job/<name>`). Its name is a hash of its template, so nothing makes a new one | fix the cause, then delete the Job (Fix, below): self-heal makes a new one |
| Every Application with `ComparisonError` … `unable to resolve` the branch | The branch was deleted on GitHub, as it is when its pull request merges | `KIND_REVISION=main make kind-up`, or your next branch |
| A PolicyReport still shows a failure after the policy was fixed | A result from a rule that no longer applies stays until Kyverno's next background scan (hourly) | delete that report: `kubectl --context kind-rarebit -n rarebit delete policyreport <name>`; Kyverno rebuilds it from the policies as they are |
| `make kind-up` stops: `wait-add-on-kinds: still missing …`, or a service has no ServiceMonitor or ScaledObject while its Application is Synced and Healthy | Its add-on's CRD isn't in (`kubectl --context kind-rarebit get crd servicemonitors.monitoring.coreos.com scaledobjects.keda.sh`), or Argo CD's controller missed the kind (ADR 0183) | the add-on's Application, if the CRD is missing; otherwise keep the controller's log (`kubectl --context kind-rarebit -n argocd logs argocd-application-controller-0 > controller.log`), restart it (`kubectl --context kind-rarebit -n argocd rollout restart statefulset argocd-application-controller`), then `make kind-up` again. `couldn't read the cluster` is neither: the cluster or its address |
| No `rarebit` targets in Prometheus right after a sync | The operator writes the new scrape jobs, and Prometheus loads them on its config reloader's next round, within a few minutes | wait for the next reload; `up{namespace="rarebit"}` shows each pod at 1 |
| A page on 127.0.0.1:8090 answers 404 from Traefik, or Traefik's log says `forbidden` | Traefik routes only Ingresses in the namespaces it serves (`rarebit`, and `preview-routes` for previews), and reads only what its roles allow (ADR 0166): an Ingress anywhere else is never seen, and a Traefik upgrade that reads a new kind is refused | `kubectl --context kind-rarebit -n traefik logs deploy/traefik --since=10m \| grep -i forbidden` names the kind and namespace. A namespace Traefik should serve goes into `providers.kubernetesIngress.namespaces` with a Role, and a new kind into the roles, in `deploy/platform/traefik/values.yaml`; `make deploy` checks both |
| `Unable to create … port is already allocated` from kind | Something else listens on 127.0.0.1:8090 or 5001 | stop it, then `make kind-up` |
| Pods `Pending`, or `OOMKilled` in `monitoring` or `kyverno` | Docker's VM ran out of memory: with the add-ons, kind's three nodes used about 6.4 GiB together (`docker stats`, 2026-11-29), of which the pods about 2.5 (monitoring about 1, Argo CD 0.7, Kyverno 0.3, the services and Postgres 0.3) and the rest each node's own Kubernetes and caches | check Docker's memory: `docker info --format '{{.MemTotal}}'`, and WSL's limit in `%UserProfile%\.wslconfig`; or `make kind-down` when kind isn't in use |

Removing or renaming an add-on file deletes its Application but leaves what it deployed (`preserveResourcesOnDeletion`), and Argo CD never deletes the namespace or the Postgres cluster (`Delete=false`), nor Kyverno's CRDs (`Prune=false`). To get rid of them, `make kind-down`. A service's Application works the same way (ADR 0058): when the cluster Secret loses its `rarebit/env` label, every Application goes and every pod keeps running, until the label is back.

Whoever can push to the branch the cluster deploys controls the cluster: the `platform` project may install CRDs, webhooks and RBAC, on nodes that are privileged containers (ADR 0052). Deploy only branches you trust. Traefik reads only the namespaces it serves, `rarebit` and `preview-routes` (ADR 0166): it can't read Argo CD's or the add-ons' Secrets.

## Fix

Everything here changes only the local kind cluster and Docker on this machine:

- **An Application stuck after a fix was pushed:** press **Refresh** in the UI. Or ask for a hard refresh, which reads git now:

  ```bash
  kubectl --context kind-rarebit -n argocd annotate application <name> argocd.argoproj.io/refresh=hard --overwrite
  ```

- **A sync that ran out of retries:** once the cause is fixed and pushed, start a sync, as the UI's **Sync** button does:

  ```bash
  kubectl --context kind-rarebit -n argocd patch application <name> --type merge -p '{"operation":{"initiatedBy":{"username":"admin"},"sync":{}}}'
  ```

- **A failed migrate Job:** delete it, and self-heal makes a new one from the same template:

  ```bash
  kubectl --context kind-rarebit -n rarebit delete job -l app.kubernetes.io/name=validator-migrate
  ```

- **Something made by hand:** nothing to do. Self-heal puts back what git says within the next look at the cluster.
- **Start over:**

  ```bash
  make kind-down
  make kind-up
  ```

## Verify

- `kubectl --context kind-rarebit -n argocd get applications`: every row `Synced` and `Healthy`.
- `make kind-smoke` passes: bots play a full game through Traefik.

## Roll back or escalate

- **A bad change to `deploy/`:** revert the commit and push. Argo CD deploys the revert like any other commit: while the bad rollout is still failing, since a service's sync doesn't wait for its health (ADR 0059), and while a sync the bad commit broke is still retrying, since each try takes the latest commit (ADR 0060). A broken rollout shows as `Synced` and `Degraded`, not as a failed sync.
- **A bad image from your checkout:** check out the last good commit, then `make kind-up`.

## Prevention

- `make deploy` renders every service in every environment, kind included, before a push.
- The render test checks kind's add-on files, and that no `image-tags.yaml` pins a local digest in git.
