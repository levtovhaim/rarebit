# 0051. Argo CD deploys each environment from git: an app-of-apps with two ApplicationSets, which read each cluster's own settings from its Argo CD cluster Secret

- **Status:** accepted; the migrate Job retrying until Postgres answers superseded by ADR 0056 (migrate waits for its database itself), and prune removing a whole service by ADR 0058 (the services keep their workloads when their Application goes), and what the `rarebit-platform` project deploys by ADR 0155 (a Secret, the validator's read-only login)
- **Date:** 2026-11-29
- **Deciders:** platform owner

## Context

- **Until now, a person installs the cluster's contents with Helm** (ADR 0048). Nothing keeps the cluster matching git, and the order is a person's to follow.
- **The plan puts everything in the cluster under Argo CD:**
  - a bootstrap installs Argo CD itself;
  - git holds the rest.
- **Some of what an environment needs can't be in git:**
  - on kind, the images built from a developer's checkout, whose digests differ on every machine (ADR 0052);
  - in AWS, the registry's host, which holds the account ID (ADR 0035);
  - everywhere, the branch the environment deploys.
- **The services start in any order and already cope with that:**
  - the migrate Job retries until Postgres answers (its `backoffLimit`, ADR 0014);
  - the validator stays unready until the first migrate;
  - the game stays unready without Redis.
- **Some add-ons hold state:**
  - the app namespace holds the secrets git doesn't hold;
  - Postgres holds its volume, and nothing is backed up yet (#72).
- **The first environment is kind** (ADR 0052). Prod comes later (#78).
- **Argo CD v3.6.3** is 5 days old today, under the 7-day floor. It fixes four HIGH advisories open in v3.6.2:
  - GHSA-w7rw-fg89-2cjf: one unauthenticated request crashes the API server;
  - GHSA-mfgm-4p7x-3ccr;
  - GHSA-rxm8-qc6h-3c8h;
  - GHSA-rvmf-gjc9-wjgq.

## Decision

**A bootstrap installs Argo CD; from then on, Argo CD deploys everything else from git.** It runs once per cluster and installs:

1. Argo CD, with chart `argo-cd` 10.19.1 (2026-11-24, the first chart with v3.6.3, taken under the security exception) and the values in `deploy/argocd/values.yaml`;
2. the app namespace and the Redis password, the one secret git can't hold;
3. the cluster's settings for Argo CD (below);
4. the root Application, `deploy/argocd/root.yaml`.

**One Argo CD per cluster:**
- each manages only itself, `https://kubernetes.default.svc`;
- Application names carry no environment.

**An app-of-apps:**

- **The root Application syncs `deploy/argocd/apps/`:**
  - the AppProjects;
  - two ApplicationSets, which create every other Application.
- **Each AppProject lists what its Applications may deploy, and where:**
  - `root`: only AppProjects and ApplicationSets, in `argocd`;
  - `platform`: the operators' chart repositories, their own namespaces, and the cluster-wide kinds an operator installs (CRDs, webhooks, RBAC, an ingress class, namespaces);
  - `rarebit-platform`: the app namespace and the Postgres `Cluster`, nothing else;
  - `rarebit`: this repo only, the `rarebit` namespace only, and only the kinds the shared chart renders;
  - Argo CD's own `default` project is emptied, so nothing can land in it.
- **Every Application syncs automatically,** with:
  - prune: what leaves git leaves the cluster;
  - self-heal: a change made by hand is put back;
  - 10 retries, backing off from 10 s up to 3 min.

**Two ApplicationSets, each a matrix of two generators:**

1. **The cluster generator:** every cluster Argo CD knows that has the label `rarebit/env`.
2. **A git generator,** at the branch that cluster deploys:
   - **`platform`:** one Application per file in `deploy/envs/<env>/platform/`. Each file names an add-on, its namespace and its project, and either a chart (repository, name, exact version, with its values in `deploy/platform/<addon>/values.yaml`) or a folder of manifests in `deploy/platform/`.
   - **`services`:** one Application per folder in `deploy/apps/`, from the shared chart (ADR 0045). Its value layers are the ones `platform/env.sh` passes to Helm: the service's own, then the environment's, then the environment's image tag.

**Each cluster's settings live on its Argo CD cluster Secret, which the bootstrap writes and git never holds:**

| On the Secret | What it holds | Read by |
|---|---|---|
| label `rarebit/env` | the environment, so `deploy/envs/<env>/` | both ApplicationSets |
| annotation `rarebit/revision` | the branch to deploy | every git source |
| annotation `rarebit/registry` | the registry the cluster pulls our images from | `services` |
| annotations `rarebit/image-<service>` | `<tag>@<digest>` of each image the bootstrap built | `services`, as the last and strongest values layer, for those services only |

**Values from git and from the Secret never become YAML of their own.**
- The platform ApplicationSet's `templatePatch` and the services' Helm `values` are text, parsed after they're filled in.
- So every value goes in through `toJson`: a quote or a newline in a file or an annotation can't add a field.
- The render test holds add-on files to a strict form: Kubernetes names, a project that allows the namespace, a chart repository from that project's list, manifests under `deploy/platform/`.
- An environment's add-ons always need a code owner's review (`.github/CODEOWNERS`), unlike its `image-tags.yaml` files.

**What holds state is never deleted by Argo CD:**
- the platform ApplicationSet keeps what an Application deployed when the Application itself goes (`preserveResourcesOnDeletion`);
- the app namespace and the Postgres cluster carry `Delete=false,Prune=false`.

**No ordering across Applications:** they converge by retrying.
- A sync wave is used only inside the root, so the projects exist before the ApplicationSets that use them.
- The Postgres cluster waits for its operator's CRD the same way (`SkipDryRunOnMissingResource`, on that object alone).

## Alternatives considered

| Option | Why not |
|---|---|
| The root as a Helm chart, with the branch and image tags as its values | ApplicationSets inside a Helm template need every `{{` escaped; and the per-cluster settings end up as parameters on one Application instead of on the cluster |
| Image digests and the registry in git, per environment | A local build's digest means nothing on another machine, and the registry holds the account ID (ADR 0035) |
| Plain Applications, one file per add-on per environment | A copy per environment, with the branch written into each |
| Ordering by sync waves across Applications, or Progressive Syncs | Needs a custom health check for Applications, or a feature Argo CD still marks alpha; the services already cope with starting in any order |
| One Argo CD for every cluster (hub and spoke) | One cluster per environment, each up only while it's used; a hub would need its own always-on cluster |
| Flux | The target stack is Argo CD |

## Consequences

- **Good:**
  - **The cluster's contents come from git:** a push is the next deploy, within about 90 s (Argo CD's 60 s look at git, plus up to 30 s jitter), and a change made by hand is put back.
  - **What git can't hold is in one place per cluster,** visible with `kubectl get secret in-cluster -n argocd -o yaml`.
  - **Renaming an add-on file, or a cluster losing its label,** deletes Applications but not the data under them.
- **Bad / risks:**
  - **The first sync shows errors that clear by themselves:** Postgres before its CRD, services before the namespace's objects.
  - **A sync that runs out of its 10 retries (about 20 min) stays failed** until someone starts it again (`docs/runbooks/kind.md`).
  - **A failed migrate Job stays failed:** its name is a hash of its template, so nothing makes a new one until it's deleted (the runbook).
  - **GitHub is a dependency of every sync.** Without it, nothing new deploys, though what runs keeps running.
  - **Whoever can push to the branch a cluster deploys controls that cluster,** through the `platform` project. On `main`, that's the ruleset's review (CLAUDE.md → Review).
  - **The `platform` project is as powerful as the cluster:** operators need CRDs, webhooks and RBAC. Code-owner review of `deploy/` guards it until the hardening in #78.
  - **Argo CD's admin user is the only login** (no SSO). Its password is in `argocd-initial-admin-secret`, and it's reached only through `kubectl port-forward`.
  - **Argo CD v3.6.3 is under the 7-day floor**, for the security fixes it carries.
- **Follow-ups:**
  - **prod onto these ApplicationSets (#78):** its add-on files and projects, the registry for services whose tags come from git, SSO, sync impersonation, and a promotion-only CI check;
  - **the rest of the platform on kind (#79):** kube-prometheus-stack, Kyverno in Audit mode, KEDA;
  - **previews per pull request (#80):** a third ApplicationSet, with the pull request generator.

## How we'll know it was right

- `make kind-up` gets from nothing to a playable game in 15 minutes or less, with only Argo CD installed by hand.
- A change merged to a service's values reaches the cluster without a command.
- Prod moves onto these ApplicationSets (#78) with additions, its add-on files and projects, and no rewrite.
