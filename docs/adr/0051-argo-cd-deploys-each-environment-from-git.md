# 0051. Argo CD deploys each environment from git: an app-of-apps with two ApplicationSets, which read each cluster's own settings from its Argo CD cluster Secret

- **Status:** accepted
- **Date:** 2026-11-29
- **Deciders:** platform owner

## Context

- **Until now, a person installs the cluster's contents with Helm** (ADR 0048). Nothing keeps the cluster matching git, and the order is a person's to follow.
- **The plan puts everything in the cluster under Argo CD:**
  - a bootstrap installs Argo CD itself;
  - git holds the rest.
- **Some of what an environment needs can't be in git:**
  - on kind, the images built from a developer's checkout, whose digests differ on every machine;
  - in AWS, the registry's host, which holds the account ID (ADR 0035);
  - everywhere, the branch the environment deploys.
- **The services start in any order and already cope with that:**
  - the migrate Job retries until Postgres answers (its `backoffLimit`, ADR 0014);
  - the validator stays unready until the first migrate;
  - the game stays unready without Redis.
- **The first environment is a local kind cluster**, which costs nothing. Prod moves onto the same layout in a later change.
- **Argo CD v3.6.3** is 5 days old today, under the 7-day floor. It fixes four HIGH advisories open in v3.6.2, among them GHSA-w7rw-fg89-2cjf: one unauthenticated request crashes the API server.

## Decision

**A bootstrap installs Argo CD; from then on, Argo CD deploys everything else from git.** The bootstrap is `deploy/kind/kind.sh` on kind. It installs:

1. Argo CD, with chart `argo-cd` 10.19.1 (Argo CD v3.6.3, taken under the security exception) and the values in `deploy/argocd/values.yaml`;
2. the app namespace and the Redis password, the one secret git can't hold;
3. this cluster's settings for Argo CD (below);
4. the root Application, `deploy/argocd/root.yaml`.

**An app-of-apps:**

- **The root Application syncs `deploy/argocd/apps/`:**
  - the AppProjects;
  - two ApplicationSets, which create every other Application.
- **Each AppProject lists what its Applications may deploy, and where:**
  - `root`: only AppProjects and ApplicationSets, in `argocd`;
  - `platform`: the add-ons' chart repositories, their namespaces, and the cluster-wide kinds they install (CRDs, webhooks, RBAC, an ingress class, namespaces);
  - `rarebit`: this repo only, the `rarebit` namespace only, and only the kinds the shared chart renders.
- **Every Application syncs automatically,** with prune (what leaves git leaves the cluster) and self-heal (a change made by hand is put back).

**Two ApplicationSets, each a matrix of two generators:**

1. **The cluster generator:** every cluster Argo CD knows that has the label `rarebit/env`.
2. **A git generator,** at the branch that cluster deploys:
   - **`platform`:** one Application per file in `deploy/envs/<env>/platform/`. Each file names an add-on, its namespace, and either a chart (repository, name, exact version, with its values in `deploy/platform/<addon>/values.yaml`) or a folder of manifests.
   - **`services`:** one Application per folder in `deploy/apps/`, from the shared chart (ADR 0045). Its value layers are the ones `platform/env.sh` passes to Helm: the service's own, then the environment's, then the environment's image tag.

**Each cluster's settings live on its Argo CD cluster Secret, which the bootstrap writes and git never holds:**

| On the Secret | What it holds | Read by |
|---|---|---|
| label `rarebit/env` | the environment (`kind`), so `deploy/envs/<env>/` | both ApplicationSets |
| annotation `rarebit/revision` | the branch to deploy | every git source |
| annotation `rarebit/registry` | the registry the cluster pulls our images from | `services` |
| annotations `rarebit/image-<service>` | `<tag>@<digest>` of each image the bootstrap built | `services`, as the last and strongest values layer, for those services only |

**No ordering across Applications:** they converge by retrying, with 10 tries and backoff from 10 s up to 3 min. A sync wave is used only inside the root, so the projects exist before the ApplicationSets that use them. The Postgres cluster waits for its operator's CRD the same way (`SkipDryRunOnMissingResource`).

**On kind:**
- **The cluster:** one control plane and two workers, on Kubernetes 1.37 like EKS.
- **The entry point:** Traefik serves the same Ingress objects the ALB reads in prod, with ingress class `traefik`, on NodePort 30080, published on 127.0.0.1:8090.
- **The registry:** a local one at `localhost:5001`, which is kind's documented setup.
- **The images:** built from the checkout and tagged `local-<sha7>`, or `local-<sha7>-dirty` from a working tree with changes, and pinned by digest.
- **The shared chart** accepts the `traefik` class and that registry, and nothing else new.

## Alternatives considered

| Option | Why not |
|---|---|
| The root as a Helm chart, with the branch and image tags as its values | ApplicationSets inside a Helm template need every `{{` escaped; and the per-cluster settings end up as parameters on one Application instead of on the cluster, where a second cluster gets its own |
| kind's image digests in git (`deploy/envs/kind/*/image-tags.yaml`) | A digest built on one machine means nothing on another; every developer would commit their own |
| kind pulling prod's images from ECR | Needs an AWS login and the account ID on every laptop, and runs main's images instead of the checkout's |
| Plain Applications, one file per add-on per environment | A copy per environment, with the branch written into each |
| Ordering by sync waves across Applications, or Progressive Syncs | Needs a custom health check for Applications, or a feature Argo CD still marks alpha; the services already cope with starting in any order |
| Flux | The target stack is Argo CD |
| Argo CD first on EKS | About $0.36/h for every iteration; the same files move to EKS after kind |

## Consequences

- **Good:**
  - **The cluster's contents come from git:** a push is the next deploy, within about 90 s (Argo CD's 60 s look at git, plus up to 30 s jitter), and a change made by hand is put back.
  - **What git can't hold is in one place per cluster,** visible with `kubectl get secret in-cluster -n argocd -o yaml`.
  - **The same two ApplicationSets will serve prod,** with a second cluster Secret: `rarebit/env: prod`, and its registry from the account ID.
- **Bad / risks:**
  - **kind deploys the branch as pushed,** while the images come from the checkout. The two can differ; the bootstrap says so when they do.
  - **The first sync shows errors that clear by themselves:** Postgres before its CRD, services before the namespace's objects.
  - **GitHub is a dependency of every sync.** Without it, nothing new deploys, though what runs keeps running.
  - **Argo CD's admin user is the only login** (no SSO), with its password in `argocd-initial-admin-secret`, reached only through `kubectl port-forward`.
  - **Argo CD v3.6.3 is under the 7-day floor**, for the security fixes it carries.
- **Follow-ups:**
  - prod onto these ApplicationSets, replacing the Helm commands in `platform/env.sh` (ADRs 0048, 0049);
  - the rest of the platform on kind: kube-prometheus-stack, Kyverno in Audit mode, KEDA;
  - previews per pull request (a third ApplicationSet, with the pull request generator).

## How we'll know it was right

- `make kind-up` gets from nothing to a playable game in 15 minutes or less, with only Argo CD installed by hand.
- A change merged to a service's values reaches the cluster without a command.
- Prod moves onto the same ApplicationSets without changing them, only by adding its cluster's Secret.
