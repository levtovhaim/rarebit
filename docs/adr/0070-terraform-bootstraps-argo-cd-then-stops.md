# 0070. In AWS, Terraform installs Argo CD and the root Application, then stops; Argo CD deploys everything else from git

- **Status:** accepted; supersedes ADR 0048
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Until now, prod's add-ons and services were installed by `platform/env.sh` with Helm** (ADR 0048), while kind ran the same charts through Argo CD's ApplicationSets (ADR 0051). Two ways to deploy one platform: what prod ran was whatever the last `env.sh up` installed, and nothing put back a change made by hand.
- **Argo CD itself can't come from Argo CD,** and neither can what git can't hold:
  - the registry's host, which holds the account ID (kept out of git, ADR 0035);
  - which branch the cluster follows;
  - facts that exist only once AWS has made them: the cluster's creation time, the backups in S3 (ADR 0073);
  - secrets (ADR 0071).
- **Prod's image tags come from git** (`deploy/envs/prod/<service>/image-tags.yaml`, the promotion lane), but the services ApplicationSet set `image.registry` only next to a tag the bootstrap built (kind), so prod's render had no registry.
- **The environment is created and destroyed every day,** so the bootstrap runs every day too, from the operator's machine (ADR 0049) or the nightly teardown (ADR 0075).

## Decision

**A Terraform unit per environment, `infra/live/<env>/gitops` (module `infra/modules/gitops`), after `network` and `eks`:**
- installs Argo CD from the chart pinned in `deploy/argocd/chart.yaml` with `deploy/argocd/values.yaml`, the same chart and values kind's bootstrap installs (one pin for both);
- writes the cluster Secret the ApplicationSets read, with the same label and annotations kind's bootstrap writes: `rarebit/env`, `rarebit/revision` (main, or a branch to try), `rarebit/registry`, and `rarebit/values-<add-on>` for an add-on that needs values only AWS knows (Postgres's, ADR 0073);
- applies `deploy/argocd/root.yaml`, the same file kind applies, with the branch set;
- makes the passwords External Secrets reads (ADR 0071);
- **and stops.** Nothing else in the cluster is Terraform's. The cluster Secret and the root go in as one Helm release of a chart that renders what it's given, since `kubernetes_manifest` needs Argo CD's CRDs at plan time.

**Prod's add-ons are files in `deploy/envs/prod/platform/`,** as kind's are: the AWS Load Balancer Controller, Karpenter and its NodePool (ADR 0072), External Secrets and what it reads, CloudNativePG and Postgres, kube-prometheus-stack, Kyverno and the policies. Each operator runs in its own namespace; Karpenter has its own project, the only one that may deploy into `kube-system` (one Role its chart needs there).

**Every service of ours takes the registry from the cluster** (`global.registry` in the shared chart, set by the services ApplicationSet from `rarebit/registry`); an upstream image (Redis) names its own. The tag comes from the cluster only on kind; elsewhere from git.

**One Argo CD per cluster:** Application names carry no environment, and every project allows only `https://kubernetes.default.svc`.

**Grafana and Argo CD's UI are reached by `kubectl port-forward`,** as on kind: nothing public, no TLS to manage, and the cluster's API answers only the operator's address.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep Helm from `env.sh` for prod | Two deploy paths for one platform; no self-heal, no drift detection, no history of what runs |
| Terraform `helm_release` for every add-on | Terraform and Argo CD would both claim the add-ons; a change in git wouldn't reach the cluster until someone ran `apply` |
| `env.sh` installs Argo CD with Helm, as kind's script does | The bootstrap's inputs (the account, the backups in S3, the passwords) are AWS facts Terraform already reads, with a plan to review; a script would compute them again, unreviewed |
| A separate Argo CD that manages every environment | Its own cluster, always on, for one environment that lives a few hours a day |
| Grafana on the shared ALB, or Amazon Managed Grafana | A login page on the internet that needs TLS and a source rule first; or a monthly cost per user, while everything else bills by the hour |

## Consequences

- **Good:**
  - kind and prod deploy the same way, from the same ApplicationSets and charts; prod's state is what git says, and Argo CD puts back a change made by hand;
  - Terraform's part is small and the same on every `up`: three releases' worth of plan, read by a person before it applies;
  - a new add-on is a file in `deploy/envs/<env>/platform/`, reviewed like code.
- **Bad / risks:**
  - **the teardown can't just delete the Applications** (ADR 0058): `env.sh down` stops Argo CD's controllers, deletes the services' objects by label and waits for the ALB, deletes Postgres and Karpenter's nodes, then destroys the units;
  - **`prod/gitops` can't be planned in pull requests:** its plan reads the cluster's description and the eks unit's state, both private (ADR 0042), and needs the cluster to exist. It's in `private_state_units`;
  - **Argo CD's admin login is still the initial secret,** behind port-forward and the IP-restricted API. SSO, sync impersonation and default-deny NetworkPolicies come before anyone else gets access (#78's list).
- **Follow-ups:** Argo CD's admin login and impersonation (#78); OCI charts by digest instead of HTTP repositories by version (#78).

## How we'll know it was right

- `plat env up` from nothing: every Application Synced and Healthy, and the game playable at the ALB, within 30 minutes (the sprint's gate, recorded in the pull request).
- A change merged to main reaches prod without anyone running a command.
