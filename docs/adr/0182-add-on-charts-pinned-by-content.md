# 0182. The add-on charts are pinned by content: an OCI digest, or the chart's archive in git

- **Status:** proposed
- **Date:** 2026-12-15
- **Deciders:** platform owner (to decide)

The last hardening item of #78. If accepted, it changes how [0051](0051-argo-cd-deploys-each-environment-from-git.md)'s add-on files name a chart, and the chart sources its projects allow. Nothing in the repository changes with this record.

## Context

**Images are pinned by digest, charts only by version.** A version is a name: whoever controls the chart's repository, or the registry's tag, can serve other bytes under it. `make deploy` checks the bytes it downloads in CI. Argo CD downloads the chart again, later, by the same name:

- **on a new cluster:** every chart, at every `plat env up`;
- **on a running cluster:** Argo CD v3.6.3 drops its copy of a chart after 24 hours (`--repo-cache-expiration`), or when its repo server restarts.

Every add-on syncs automatically, with self-heal, so other bytes would be deployed under the same version, with no commit and no review.

**Nothing on the way notices.** Tested with Helm 4.3.2, the version we pin and the one in Argo CD v3.6.3, against a local chart source that serves an altered copy of Kyverno's chart, the same size as the original:

| The source serves | HTTP repository, by version | OCI, by version | OCI, by digest |
|---|---|---|---|
| an altered archive, the index or manifest unchanged | **installed**: Helm doesn't compare the archive with the index's `digest` | refused | refused |
| an altered manifest for every request | not applicable | **installed** | refused |
| a moved tag, the old digest still there | not applicable | **installed** | the original chart |

Argo CD's own OCI client (`util/oci` at v3.6.3) gives the same answers for the two OCI columns, against the same source.

**Our eleven charts** (2026-12-15). "Same bytes" means the sha256 of the archive from the HTTP repository equals the digest of the chart layer in the OCI artifact.

| Chart | Today | Published as OCI too | Same bytes |
|---|---|---|---|
| argo-cd 10.19.1 | HTTP | `ghcr.io/argoproj/argo-helm/argo-cd` | yes |
| kube-prometheus-stack 93.7.0 | HTTP | `ghcr.io/prometheus-community/charts/kube-prometheus-stack` | yes |
| kyverno 3.10.0 | HTTP | `ghcr.io/kyverno/charts/kyverno` | yes |
| external-secrets 2.15.0 | HTTP | `ghcr.io/external-secrets/charts/external-secrets` | yes |
| cloudnative-pg 0.29.2 | HTTP | `ghcr.io/cloudnative-pg/charts/cloudnative-pg` | yes |
| alloy 1.16.0 | HTTP | `ghcr.io/grafana/helm-charts/alloy` | yes |
| loki 7.7.0 | HTTP | `ghcr.io/grafana/helm-charts/loki` | yes |
| traefik 42.4.1 (kind only) | HTTP | `ghcr.io/traefik/helm/traefik` | no: the same 69 files, packed differently |
| karpenter 1.15.3 | OCI, by version | `public.ecr.aws/karpenter/karpenter` | only in OCI |
| aws-load-balancer-controller 3.6.3 | HTTP | none found: its publish script writes only the HTTP index | – |
| keda 2.21.1 | HTTP | none found: its README and contributing guide name only the HTTP repository | – |

**What an altered chart would reach,** from the projects, their sync accounts ([0156](0156-each-argo-cd-project-syncs-as-its-own-account.md)) and the pods' AWS roles. No policy refuses a foreign image there: Kyverno's image policies cover `rarebit` only. A pod gets the AWS role of the service account it runs as, and nothing checks which one it names, so rights to run a pod in a namespace are rights to the roles there.

| Charts | Project | In the cluster | In AWS |
|---|---|---|---|
| argo-cd | none: the bootstrap installs it with an admin's rights | everything | every pod's role |
| kube-prometheus-stack, kyverno, external-secrets, cloudnative-pg, aws-load-balancer-controller | `platform` | nearly everything: it may bind and escalate any role, and any of them may run pods in the others' namespaces | External Secrets' role (the environment's SSM parameters, and the shared ones it's given) and the load balancer controller's; with the rights it can give itself, every pod's |
| karpenter | `karpenter` | `karpenter` and `kube-system`, and what its three ClusterRoles could be widened to: escalating a role by name allows any rule in it | Karpenter's role (starts and stops instances) and the EBS driver's; with a widened role, every pod's |
| keda | `keda` | `keda`, `kube-system` and `rarebit`, and the same for its four | Postgres's backup role (reads, writes and deletes the environment's backups) and the EBS driver's; with a widened role, every pod's |
| alloy, loki | `logging` | the `logging` and `rarebit` namespaces: no ClusterRole, but any rule in the Role `alloy`, such as reading Secrets in `rarebit` | Postgres's backup role |
| traefik | `traefik` | kind only | none |

**What our tools take as a digest pin,** each tried or read at the version we run:

- **Argo CD v3.6.3:**
  - **A Helm repository source (`chart:`), HTTP or OCI, can't.** It resolves the revision as a version, and a digest fails with `improper constraint`. Karpenter's source is this kind today.
  - **A native OCI source can:** `repoURL: oci://<registry>/<chart>`, `path: .`, and a `targetRevision` that is "the desired image tag or digest" (its `docs/user-guide/oci.md`). It resolves every revision to a digest and checks the bytes it copies against it.
  - **`3.10.0@sha256:…` works too, but the version in it is only a label:** `3.9.0@` with 3.10.0's digest deploys 3.10.0.
  - **A project can allow one chart:** `sourceRepos` matches the whole `oci://` address, so another chart of the same registry is refused.
- **Helm 4.3.2** (`make deploy`, `make kind-up`) takes `oci://…@sha256:…`. Given `--version` as well, it fails when the version's tag and the digest differ.
- **Terraform's helm provider 3.3.0** (`infra/modules/gitops` installs Argo CD's chart with it) takes the same `oci://…@sha256:…` and, with `version` set, fails when the two differ. Tried with its `helm_template` data source, which finds a chart the same way `helm_release` does.
- **Renovate 45.35.2 can't keep such a pin up to date under the 7-day floor:**
  - its `docker` datasource, the one that follows digests, has release dates for Docker Hub only. An update without a date is held back (`minimumReleaseAgeBehaviour`'s default);
  - its `helm` datasource reads only an `index.yaml`. Our rule for Karpenter's chart (`renovate.json`) points that datasource at the OCI registry, so **today it finds no update for it** (the dependency dashboard: `Failed to look up helm package karpenter: no-result`);
  - the dates in an index can be wrong, too: all 477 versions in the load balancer controller's index carry the same date, 2026-12-15: its publish script rebuilds the whole index, and every version with it.

## Decision

**Proposed, option A: nine charts by OCI digest, and the two that have no OCI artifact as their archive in git.**

- **Each add-on file names the OCI chart, its version and its digest.** The ApplicationSet makes a native OCI source of it, with `<version>@<digest>` as the `targetRevision`. Argo CD doesn't check that the two match: only `make deploy` does. Each project's `sourceRepos` lists exactly its charts.
- **Argo CD's own chart the same way,** in `deploy/argocd/chart.yaml`, for both bootstraps.
- **`aws-load-balancer-controller` and `keda` are committed** as upstream's `.tgz` in a small wrapper chart under `deploy/`, with its sha256 next to it. They're 43 and 122 KB. Argo CD then reads them from the same commit as their values.
- **`make deploy` refuses** a chart without a digest, a version whose tag isn't that digest (Helm does this), and an archive that isn't its recorded sha256. It renders from the pinned bytes.
- **A version bump updates the digest in the same pull request,** with a script, as `mise.lock` does (ADR 0164). Renovate still proposes the version, from a source with dates; until the digest follows, `make deploy` fails.

## Alternatives considered

First, what each option would do when a chart is altered at its source, under the version we run; then why not the others.

| Option | In CI | In the cluster |
|---|---|---|
| **A.** OCI digest, or the archive in git (proposed) | the same bytes, or a failed check | the same bytes, or a failed sync, which should leave the running add-on alone (see Not verified) |
| **B.** HTTP, with each archive's sha256 in a lock file that `make deploy` checks | a failed check, the next time a change runs `make deploy` | **deployed**, with the rights in the table above |
| **C.** Every chart mirrored to our ECR, by digest | not read: CI and the cluster use the mirror | not read |
| **D.** By version, as today | not noticed, unless the render breaks a rule | **deployed** |

| Option | Why not |
|---|---|
| B | It tells us, late, and stops nothing: CI and Argo CD download the chart at different times, and a source can answer them differently. It needs the same digest to update at each bump as A does. It would fully protect only Argo CD's own chart, if the bootstraps installed the archive they had just checked |
| C | The strongest on availability: an upstream that goes away changes nothing. The storage costs under a cent a month (the eleven archives are 3.2 MB). But it needs eleven repositories (an apply of `_global/ecr`), a job that may push to them, and an ECR login for Argo CD, whose tokens last 12 hours. External Secrets could renew the login, but its own chart would be behind it, and kind would need AWS to start |
| D | $0 and no work. Any of eleven upstreams can then change what runs on prod, within about a day or at the next bootstrap, most of them with rights close to cluster-admin |
| Every chart in git, as for the two | No registry at all, but the archives of eleven charts at every bump: kube-prometheus-stack's alone is 1 MB, over the 500 KB limit on a file |
| Check the publishers' signatures instead | Five of the nine OCI artifacts carry a Helm provenance file, the others none. It proves who packed a chart, not that it's the one CI checked |

## Consequences

- **Good:**
  - The chart Argo CD renders is the archive CI checked, byte for byte, until a commit changes it.
  - A changed or deleted upstream chart should fail loudly, in CI or as a failed sync, and not touch the running add-ons.
  - A project's sources shrink from whole chart repositories to single charts.
  - No AWS change and no cost.
- **Bad / risks:**
  - **A chart that's already bad when we take it stays bad.** The digest keeps what we reviewed; the 7-day floor and the review of the render are still what stands before it.
  - **A bump takes one more step,** the digest, until something automates it.
  - **A committed archive doesn't show in a diff:** the reviewer reads the render `make deploy` makes.
  - **The wrapper can change a render.** KEDA's 32 objects come out the same. The load balancer controller's 19 do too, but for the certificate it makes at every render (ADR 0124) and two webhook selectors that come out as `null` instead of absent. The pull request that adds it has to settle those, or commit that chart unpacked (its largest file is 130 KB; KEDA's is 668 KB, over the limit).
  - **Every chart source changes kind at once,** on prod at the next `plat env up`. A source that fails leaves its add-on out.
- **Not verified:** an Application with a native OCI source on a running cluster. The tests above ran Argo CD's client and Helm, not a whole repo server with our values files from git, and no failed sync. The pull request that switches proves it with `make kind-up` from zero.
- **Follow-ups, if accepted:**
  - the switch itself: the ApplicationSet, the projects, the add-on files, both bootstraps, the `argocd_chart` variable (it accepts only `https://` today), the script and the checks;
  - Renovate's rule for Karpenter's chart, replaced with one that reads its GitHub releases, which have dates. It's worth doing whatever is decided here.

## How we'll know it was right

- After `make kind-up` from zero, and at the next `plat env up`, every add-on is Synced and Healthy, and the revision Argo CD reports for its chart is the digest in git.
- In `make deploy`, a wrong digest, a version with another chart's digest and an altered archive each fail the check.
- We revisit if a bump regularly waits on its digest, if an upstream stops publishing to its registry, or if a registry being down stops a `plat env up`: then C.
