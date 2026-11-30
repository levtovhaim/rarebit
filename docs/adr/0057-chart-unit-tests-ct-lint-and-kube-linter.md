# 0057. The shared chart has unit tests (helm-unittest), ct lint and kube-linter, alongside render.sh's own checks

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **`make deploy` tests the chart through the real services** (`deploy/test/render.sh`, ADR 0045): it renders each one in each environment, and checks the golden path's rules and each service's shutdown timing against those renders.
- **So a template branch that no service uses is never rendered:** a Job's pod spec without probes, a ServiceMonitor where the CRD is missing, a single replica without a disruption budget, a TCP probe, an Ingress turned off. A change that breaks one passes until a service needs it.
- **`render.sh` checks only what it was written to check,** and only the chart's first container. Generic mistakes in the object graph, a Service whose selector matches no pod or a probe on a port the container doesn't expose, go through as long as the golden path's own rules pass.
- The usual tools for this are helm-unittest (template tests), chart-testing's `ct lint` (lint a chart with sample values) and kube-linter (best-practice checks on rendered manifests). They overlap `render.sh` and each other in places.

## Decision

**helm-unittest** tests each template's branches with sample values (`deploy/charts/service/tests/`, one suite per template):
- the sample values are in the chart's `ci/` folder: a long-running service with an Ingress, a metrics port and a ServiceMonitor, and a Job. They're not real services. helm-unittest validates them against the values schema too;
- `.helmignore` keeps the chart root's `tests/` and `ci/` out of what Helm and Argo CD render;
- a test describes a template's output: what it renders, and what it doesn't. A Job's name is pinned for the sample values, and a second test shows a different image gives a different name.

**`ct lint`** runs `helm lint --strict` with each sample values file (`deploy/test/ct.yaml`). Its checks for a chart published to a chart repository are off, each covered elsewhere:
- the version increment: Argo CD renders the chart at a git commit, and nothing selects it by its version;
- the maintainers: a service's owner is in its catalog entry;
- Chart.yaml's schema: `helm lint --strict` checks Chart.yaml itself;
- yamllint: `make check` lints every YAML file in the repo with the repo's rules.

**kube-linter** runs on every render, with every built-in check (`addAllBuiltIn`, so a newer kube-linter's new checks run too) except those `deploy/test/kube-linter.yaml` excludes, each with its reason:
- **where it overlaps `render.sh` or the values schema, both run.** kube-linter looks at every container; `render.sh` at the chart's container, with this project's exact rule: every capability dropped, not only NET_RAW; pinned by digest, not only "not latest"; memory limited and CPU never limited. A container added to the chart later is checked from the start;
- only the overlapping checks that would fire on what's deliberate are excluded: probes, which a Job doesn't have, and kubeconform's schema check, which `render.sh` already runs;
- the checks that don't fit this project are excluded with the reason;
- **accepted risks,** each excluded with its reason:
  - a Secret's value reaches a service as an environment variable (rule 5: config is env vars), so it shows in the process's environment;
  - the Secrets come from outside the chart (the bootstrap on kind, External Secrets in AWS), so a misspelled Secret name fails only at run time;
  - no NetworkPolicies yet (#72, which removes that exclusion).

**The values schema refuses `Recreate` for more than one replica.** Recreate stops every pod before the new ones start, so it's only for a single-replica store (Redis); kube-linter's rolling-update check is excluded because it fires on Redis.

All three run in `make deploy`, so in CI's deploy check; a failure prints the tool's own report.

**How each tool is trusted** (`.mise.toml`):
- chart-testing and kube-linter come through aqua. For kube-linter, aqua verifies the release's cosign signature with stackrox's key;
- helm-unittest has no aqua package, and mise doesn't check its GPG signatures. Its standalone binary, `untt`, comes from the GitHub release, so no Helm plugin is installed at run time. Each platform's archive checksum is pinned in `.mise.toml`, so mise refuses any other download. The checksums come from the release's checksum file, which was verified against the key in helm-unittest's repository;
- a lock of every tool's checksums is #88.

## Alternatives considered

| Option | Why not |
|---|---|
| `render.sh` alone, with more checks in bash | It would re-implement template tests and generic lints, without the tools' coverage of the object graph |
| One owner per rule: exclude kube-linter's checks where `render.sh` overlaps | `render.sh` checks only the chart's first container, so a sidecar would get no check at all; a test with one showed it |
| helm-unittest as a Helm plugin | `helm plugin install` fetches code at run time in every CI job; the pinned binary runs the same tests |
| kube-linter through mise's GitHub backend | It checks only GitHub's digest of whatever file is uploaded; aqua checks the publisher's signature |
| A mise lockfile with only the new tools | Installing any tool that isn't in the lock adds it to the file, so the working tree changes on every install |
| kube-linter's default checks only | The defaults leave out checks that apply here (probe ports, ServiceMonitors); every check with written exclusions makes each choice visible |
| Pod anti-affinity, which kube-linter's `no-anti-affinity` recognizes | The chart already spreads replicas with topology spread constraints, across zones and nodes, counting each rollout's pods apart; the check doesn't recognize that |

## Consequences

- **Good:**
  - the templates' branches are tested, those no real service uses included;
  - generic object-graph mistakes, and anything in a container `render.sh` doesn't look at, fail `make deploy`;
  - each exclusion has its reason written next to it.
- **Bad / risks:**
  - **three more tools to pin and bump** (`.mise.toml`; the 7-day rule). A bump of helm-unittest changes its pinned checksums, which are verified against its signing key first. A new kube-linter version can bring new checks that fail until each is fixed or excluded with a reason;
  - **a mistake in a rule both tools check fails twice:** two reports for one cause;
  - **the unit tests describe the templates' output,** so a deliberate template change updates its test too;
  - **an excluded check guards nothing:** each exclusion is a decision to revisit, the accepted risks above among them.

## How we'll know it was right

- A template change that breaks a branch no service uses fails `make deploy`. The negative controls on the PR show each suite failing on one such change.
- Each kube-linter exclusion still has a true reason when kube-linter or the chart changes.
