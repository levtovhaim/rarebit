# 0081. A preview per pull request: two Applications in its own namespace, the base from the cluster's branch and the services from the pull request

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- A pull request should be playable before it merges, including changes to the services' chart and values, without touching production or another pull request's preview (#80).
- A pull request's commit is untrusted: same-repository branches come from people and agents with push access, and its chart can render anything Kubernetes accepts.
- Argo CD already deploys each environment from git with two ApplicationSets (ADR 0051), and every service from one chart (ADR 0045).
- Previews must end by themselves: a closed pull request's environment must not outlive it.

## Decision

- **A third pair of ApplicationSets, `previews-base` and `previews`** (`deploy/argocd/apps/previews.yaml`), with the same generators: clusters labeled `rarebit/previews: enabled`, times open pull requests labeled `preview` (Argo CD's pull request generator, read as the previews GitHub App, ADR 0083), each only once CI has written its state file (ADR 0082).
- **Two Applications per pull request, in namespace `pr-<number>`:**
  - **`pr-<n>-base`** renders `deploy/preview` **from the cluster's own branch** (main in production, the deployed branch on kind), never from the pull request, in project `previews-base`: the namespace (restricted Pod Security enforced), a ResourceQuota (no Service of type LoadBalancer or NodePort) and LimitRange, the network policies, the Ingress (ADR 0080), its own Postgres (one small CloudNativePG instance, no backups) and Redis's password (random, made once).
  - **`pr-<n>`** renders every service in `deploy/apps` from the shared chart **at the pull request's commit**, with `deploy/envs/preview` as the environment layer (one replica each, no Ingress) and the pull request's own images (ADR 0082), in project `previews`, which allows only the chart's workload kinds: Deployment, Job, Service, ServiceAccount, PodDisruptionBudget. No Ingress, NetworkPolicy, quota, role or Secret, and nothing cluster-wide.
- **The network boundary is the namespace:** a default deny both ways; DNS to kube-dns; anything within the namespace; the ingress controller to the web UI and the game; CloudNativePG's operator to Postgres's status port, and Postgres to the Kubernetes API (443 or 6443).
- **A preview ends with its pull request.** When the pull request closes or loses its label, the generator stops producing both Applications. These two sets, unlike the others (ADR 0058), don't preserve what they deployed, so Argo CD deletes it, and with the base the namespace and all in it: the database and its volume, Redis, the services.
- **A janitor** (`.github/workflows/previews.yml`, `ci/preview-janitor.sh`) drops a closed pull request's state file, and every hour takes the label off a pull request with no update for 48 hours, which ends its preview.
- **CI asks for a preview:** a pull request from this repository that changes what a preview runs (the validator, game, web or deploy checks) builds all three images, and the first time, CI labels it `preview` after the push (ADR 0082). Removing the label ends the preview; later pushes don't bring it back. Promotion pull requests (ADR 0084), the agent benchmark's replays (`agent/bench-*`, opened many at once to measure CI) and forks' never get one.

## Alternatives considered

| Option | Why not |
|---|---|
| One Application per pull request from the pull request's commit, guardrails included | The pull request could change its own quota, network policies and Ingress |
| An Application per service per pull request (a matrix with the services' folders) | Five health states and no one moment when the whole preview is ready to comment on |
| A database per preview on the environment's shared Postgres (a PreSync Job) | Crosses namespaces, needs credentials to create databases in the shared cluster, and leaves databases behind when a hook fails |
| A vcluster or a cluster per preview | Minutes to start and a control plane each, for a pull request's worth of pods |
| Redis without a password, behind the network policy | Every service and test runs with one elsewhere; it would be the one environment that differs |

## Consequences

- **Good:**
  - a pull request's chart and values changes are previewed too, inside guardrails it can't change;
  - closing the pull request leaves nothing behind in the cluster;
  - a preview's data is its own, and disposable.
- **Bad / risks:**
  - **Each preview costs a Postgres and a Redis:** about 1 GiB of memory with its services. The quota caps one preview, not how many: on kind, a handful at once.
  - **The project isn't the whole fence:** a pull request's chart could name another preview's namespace, a Service type the quota refuses only once it exists, a label or an image of its choosing. A native admission policy checks what Argo CD writes into preview namespaces (ADR 0086).
  - Redis's password is random at each render and kept by `ignoreDifferences` with `RespectIgnoreDifferences`, so the base is never shown out of sync over it.
  - **The services' Application doesn't self-heal.** Both Applications go at once when the pull request closes. The base deletes the namespace, and a self-heal sync started over the missing objects would retry, holding the services' deletion until its retries ran out: Argo CD doesn't finalize an Application while an operation runs (20 minutes on kind, with the platform's retry settings). The services sync on each new commit and retry for about 2.5 minutes. A change made by hand in a preview stays until the next push. The base keeps self-heal.
- **Follow-ups:** previews in AWS (ADR 0080), behind authentication or an address allowlist on the shared ALB, since they run pull requests' code on the internet.

## How we'll know it was right

- A push gets a preview URL comment within 10 minutes, and closing the pull request removes its namespace within 10 minutes.
- A pod in one preview can't reach another preview's or the app namespace's Postgres and Redis.
