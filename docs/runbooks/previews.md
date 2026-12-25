# Runbook: previews and promotions

- **Alert(s):** none yet: a missing or failed preview shows on its pull request (the preview comment), a stuck promotion as an open `promote/` pull request
- **Service:** the platform (`deploy/argocd/apps/previews.yaml`, `deploy/preview`, `ci/preview-state.sh`, `ci/promote.sh`)
- **Severity:** ticket
- **Last fired on purpose:** never

## What it means

**A preview** (ADRs 0080–0083) is a pull request's own environment, in namespace `pr-<number>` of a cluster that takes previews (kind, for now):

1. CI builds the pull request's images, one for each service in `deploy/apps` that runs one of ours (`ci/services.sh preview-images`, ADR 0102), pushes them, and writes `pr-<number>.yaml` on the `previews` branch: the commit and each image by digest (ci.yml's `preview` job). The first time, it labels the pull request `preview`.
2. Argo CD's `previews-base` and `previews` ApplicationSets see an open pull request with the label and a file, and make two Applications: `pr-<n>-base` (namespace, quota, network policies, the route, Postgres, Redis's password, from the cluster's own branch; on kind the route is in `preview-routes`, ADR 0166) and `pr-<n>` (the services, from the pull request's commit).
3. When `pr-<n>` is Synced and Healthy, Argo CD comments the address on the pull request, as the previews GitHub App: `http://pr-<n>.preview.localhost:8090` on kind.
4. Closing the pull request, or removing its label, deletes both Applications and with them the namespace and everything in it. The janitor (`.github/workflows/previews.yml`) drops the state file, and takes the label off a pull request idle for 48 hours.

**Whose scripts run:** these jobs hold a write token (the previews branch, labels, comments), so none runs a pull request's own `ci/` before it merges: the `preview` job runs the base branch's `ci/preview-state.sh` (`git show 'HEAD^1:ci/...'`, as `ci-ok` runs the base's promotion guard), the janitor the default branch's `ci/preview-janitor.sh`, and `promote` runs on main only. A change to one of those scripts takes effect once it merges. `ci/test-write-jobs.sh` (`make check`) fails any job a pull request runs with write access that runs a `ci/` script or a local action from the pull request's checkout.

**A promotion** (ADR 0084): after a main build that pushed images, ci.yml's `promote` job opens `promote/main-<sha7>` as the promoter GitHub App, pinning the new digests in `deploy/envs/<env>/<service>/image-tags.yaml`, and turns on auto-merge. It merges itself when ci-ok passes; Argo CD then rolls the environment out from git.

## Impact on players

None: previews are for contributors, and a stuck promotion leaves an environment on its last good images.

## Diagnose (first 5 minutes)

**No preview comment within 10 minutes of a push:**

1. Did CI publish it? The run's `preview` job: skipped means no preview was wanted (a fork, a `promote/` branch, or a change outside the deploy check and the checks of the images a preview runs, without the label); failed means its log says why. Then:
   ```bash
   gh api 'repos/levtovhaim/rarebit/contents/pr-<n>.yaml?ref=previews' --jq .content | base64 -d
   gh pr view <n> --json labels --jq '.labels[].name'
   ```
2. Does the cluster take previews? `kubectl --context kind-rarebit -n argocd get secret in-cluster -o jsonpath="{.metadata.labels['rarebit/previews']}"` prints `enabled`; if not, `make kind-up` said why ("no previews").
3. Did the sets make the Applications? `kubectl --context kind-rarebit -n argocd get applicationset previews previews-base -o jsonpath='{range .items[*]}{.metadata.name}: {.status.conditions[?(@.type=="ErrorOccurred")].message}{"\n"}{end}'`, then `kubectl --context kind-rarebit -n argocd get applications -l rarebit/preview=<n>`. A generator error that names GitHub means the previews App's key or installation (`previews-github-app` in `argocd`).
4. The Applications' state: `kubectl --context kind-rarebit -n argocd get application pr-<n> -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.message}'`, then the pods: `kubectl --context kind-rarebit -n pr-<n> get pods,events --sort-by=.lastTimestamp`.
   - `ErrImagePull` from `ghcr.io` with `401`, `403` or `denied`: the service's package is still private, as a new service's is until an owner makes it public once ([images.md](images.md#make-a-package-public)).
   - A sync error from the chart about `global.registry`: the pull request is older than the move to GitHub's container registry (ADR 0185). Merge main into it.
   - The services can't sync because the namespace doesn't exist: `pr-<n>-base` failed first; its message says why.
   - An image tag or commit shown as `invalid`: the state file didn't pass the checks (ADR 0082); push again, and read the `preview` job's log.
   - A service missing from the preview (`ingest`, say) while the others run: the pull request's commit is older than that service, so its state names no image for it and the set leaves it out (ADR 0168). Merge main into the pull request to get it.
   - `validator-migrate` failing with `the role "ingest" doesn't exist after 2m0s` in the pull request that adds ingest, before it merges: the base comes from the cluster's branch, which doesn't make that role yet (ADR 0177). It goes away with the merge.
   - A sync message beginning `ValidatingAdmissionPolicy 'preview-fence'`: the pull request's chart wrote something the fence refuses (ADR 0086): another preview's namespace, a Service that isn't ClusterIP, a `cnpg.io/` label, or an image that isn't this pull request's own or Redis, by digest. Its message says which; the fix is in the pull request.
5. Healthy, but the address answers 404 on kind: Traefik doesn't see the route. It's in `preview-routes`, not the preview's namespace (ADR 0166): `kubectl --context kind-rarebit -n preview-routes get ingress,service -l rarebit/preview=<n>` lists the Ingress `pr-<n>` (its address 127.0.0.1 once Traefik has it) and the Services `pr-<n>-game` and `pr-<n>-web`, each an ExternalName for the preview's own Service. Then Traefik's log: `kubectl --context kind-rarebit -n traefik logs deploy/traefik --since=10m`. A 502 or 504 instead of 404: the route is there and the preview's Service doesn't answer, so look at its pods.
6. Healthy, but no comment: the notifications controller's log, `kubectl --context kind-rarebit -n argocd logs deploy/argocd-notifications-controller --since=30m`. "Bad credentials" or 404: the App's key, ID or installation in `argocd-notifications-secret`.

**A closed pull request's preview still there after 10 minutes:**

1. `kubectl --context kind-rarebit -n argocd get applications -l rarebit/preview=<n>`: still listed means the sets still see it (reopened? the label back?), or a deletion waiting on its finalizer (`.metadata.deletionTimestamp` set; see the events of `pr-<n>`).
2. `kubectl --context kind-rarebit get namespace pr-<n> -o jsonpath='{.status.conditions}'`: a namespace stuck `Terminating` names the object holding it, often CloudNativePG's Cluster when its operator isn't running.

**No promotion pull request after a main build:** the run's `promote` job. Skipped means no image was pushed (nothing a service runs changed). Failed: its log. "Not found" from the token step means the `promotion` environment, its `PROMOTER_CLIENT_ID` variable or its `PROMOTER_PRIVATE_KEY` secret.

**A promotion pull request that doesn't merge:** its checks. `pick the checks` failing names a file outside the promotion lane (`ci/promotion-guard.sh`); `deploy` failing names what the new pin broke in the render. The App's other pull request, from `words/voted`, has rules of its own there: [validator.md → Words players voted in](validator.md#words-players-voted-in).

## Fix

- **End a preview:** remove the `preview` label, or close the pull request. To bring it back: add the label and push.
- **A namespace stuck Terminating on kind:** start what holds it (CloudNativePG: its Application), or delete the cluster with `make kind-down`. Never remove finalizers in an environment that matters.
- **A promotion that failed ci-ok:** fix main; the next build's promotion supersedes it and closes it.
- **Undo a promotion:** a pull request that reverts its commit on main (`gh pr create` from `git revert`), which Argo CD rolls out like any change. In a hurry, run the rollback through a normal pull request too: `main` never takes a direct push (rule 1).

## Verify

- A preview: its comment says "Preview ready", and `curl -s http://pr-<n>.preview.localhost:8090/socket.io/?EIO=4 -o /dev/null -w '%{http_code}'` and the page answer on kind.
- An ended preview: `kubectl --context kind-rarebit get namespace pr-<n>` is NotFound.
- A promotion: the environment's `image-tags.yaml` on main holds the new digest, and Argo CD's Application for the service is Synced to that commit.

## Roll back or escalate

Previews are disposable: when in doubt, end it and push again. A promotion is undone by a revert pull request.

## Prevention

- Previews in AWS, with a domain, the key from External Secrets and the ALB's ingress (ADR 0080).
