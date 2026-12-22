# A tour of the platform

One short page per area. Each says what it is, why it was built that way (with its decisions), how it fails (with its runbook), and what was measured.

| # | Area | What it covers |
|---|---|---|
| 1 | [CI golden path](01-ci-golden-path.md) | `make check`, the checks each path needs, `ci-ok`, image builds |
| 2 | [CI runners](02-ci-runners.md) | the runner policy, its overrides, what the checks take, and [the two fleets it had until December 2026](../legacy/incredibuild-runners.md) |
| 3 | [Infrastructure as code](03-infrastructure-as-code.md) | Terraform modules, the Terragrunt layer, state, OIDC roles, plans on pull requests |
| 4 | [Runtime on EKS](04-runtime-on-eks.md) | bringing prod up and down, Karpenter, secrets, Postgres backups, the teardown |
| 5 | [GitOps, promotion and previews](05-gitops-promotion-previews.md) | Argo CD from git, promotion by digest, a preview per pull request |
| 6 | [Observability, alerts and autoscaling](06-observability-alerts-autoscaling.md) | metrics, alerts with runbooks, the answer SLO, KEDA |
| 7 | [Security and policy](07-security-and-policy.md) | identities and roles, Kyverno, NetworkPolicies, pinning, scanning |
| 8 | [Cost controls](08-cost-controls.md) | up only while used, budgets and alerts, the cost model |
| 9 | [Many agents in parallel](09-many-agents.md) | sandboxed agents, `plat`'s checks, spend limits, what CI does under load |
| 10 | [Developer experience](10-developer-experience.md) | `plat`, mise, make, the local stack and kind |

The pictures: [runtime](../diagrams/runtime.svg), [delivery](../diagrams/delivery.svg), [CI runners](../diagrams/ci-runners.svg), [many agents](../diagrams/agents.svg), and [CI, runners and agents end to end](../diagrams/ci-end-to-end.svg). How the parts connect: [architecture](../architecture.md). Why each choice was made: [the decisions](../adr/README.md).
