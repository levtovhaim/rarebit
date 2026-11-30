# 0057. The shared chart has unit tests (helm-unittest), ct lint and kube-linter, and each rule has one owner

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **`make deploy` tests the chart through the real services** (`deploy/test/render.sh`, ADR 0045): it renders each one in each environment, and checks the golden path's rules and each service's shutdown timing against those renders.
- **So a template branch that no service uses is never rendered:** a Job's pod spec without probes, a ServiceMonitor where the CRD is missing, a single replica without a disruption budget, a TCP probe, an Ingress turned off. A change that breaks one passes until a service needs it.
- **`render.sh` checks only what it was written to check.** Generic mistakes in the object graph, a Service whose selector matches no pod or a probe on a port the container doesn't expose, go through as long as the golden path's own rules pass.
- The usual tools for this are helm-unittest (template tests), chart-testing's `ct lint` (lint a chart with sample values) and kube-linter (best-practice checks on rendered manifests). They overlap `render.sh` and each other in places.

## Decision

**helm-unittest** tests each template's branches with sample values (`deploy/charts/service/tests/`, one suite per template):
- it runs as its standalone binary, `untt`, from its GitHub release, pinned in `.mise.toml`: no Helm plugin to install;
- the sample values are in the chart's `ci/` folder: a long-running service with an Ingress, a metrics port and a ServiceMonitor, and a Job. They're not real services;
- `.helmignore` keeps `tests/` and `ci/` out of what Helm and Argo CD render.

**`ct lint`** runs `helm lint --strict` with each sample values file (`deploy/test/ct.yaml`). Its checks for a chart published to a chart repository are off, each covered elsewhere:
- the version increment: Argo CD renders the chart at a git commit, and nothing selects it by its version;
- the maintainers: a service's owner is in its catalog entry;
- Chart.yaml's schema: `helm lint --strict` checks Chart.yaml itself;
- yamllint: `make check` lints every YAML file in the repo with the repo's rules.

**kube-linter** runs on every render, with every built-in check (`addAllBuiltIn`, so a newer kube-linter's new checks run too) except those `deploy/test/kube-linter.yaml` excludes, each with its reason:
- **where it overlaps `render.sh` or the values schema, `render.sh` or the schema keeps the rule.** Theirs is this project's exact rule: every capability dropped, not only NET_RAW; pinned by digest, not only "not latest"; memory limited and CPU never limited. One rule, one owner, one failure;
- the checks that don't fit this project are excluded with the reason, and the one that's a known gap with its issue;
- kube-linter keeps what nothing else checks: the object graph (dangling Services, Ingresses and ServiceMonitors, selectors, probe and target ports, service accounts), disruption budgets, RBAC (none yet), host namespaces, sysctls and privileged containers.

All three run in `make deploy`, so in CI's deploy check; a failure prints the tool's own report.

## Alternatives considered

| Option | Why not |
|---|---|
| `render.sh` alone, with more checks in bash | It would re-implement template tests and generic lints, without the tools' coverage of the object graph |
| helm-unittest as a Helm plugin | `helm plugin install` fetches code at run time in every CI job; the pinned binary runs the same tests |
| kube-linter's default checks only | The defaults leave out checks that apply here (probe ports, ServiceMonitors); every check with written exclusions makes each choice visible |
| Both `render.sh` and kube-linter on the overlapping rules | Two owners of one rule: two failures for one mistake, and two places to change when the rule changes |
| Pod anti-affinity, which kube-linter's `no-anti-affinity` recognizes | The chart already spreads replicas with topology spread constraints, across zones and nodes, counting each rollout's pods apart; the check doesn't recognize that |

## Consequences

- **Good:**
  - every template branch is tested, not only those the real services use;
  - generic object-graph mistakes fail `make deploy`;
  - each lint rule has one owner, with its reason written next to it.
- **Bad / risks:**
  - **three more tools to pin and bump** (`.mise.toml`; the 7-day rule). A new kube-linter version can bring new checks that fail until each is fixed or excluded with a reason;
  - **the unit tests describe the templates' output,** so a deliberate template change updates its test too;
  - **an excluded check guards nothing:** each exclusion is a decision to revisit, the `non-isolated-pod` one with #72.

## How we'll know it was right

- A template change that breaks a branch no service uses fails `make deploy`. The negative controls on the PR show each suite failing on one such change.
- Each kube-linter exclusion still has a true reason when kube-linter or the chart changes.
