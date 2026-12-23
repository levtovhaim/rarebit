# A tour of the platform

One short page per area. Each says what it is, why it was built that way (with its decisions), how it fails (with its runbook), and what was measured.

| # | Area | What it covers |
|---|---|---|
| 1 | [CI golden path](01-ci-golden-path.md) | `make check`, the checks each path needs, `ci-ok`, image builds |
| 2 | [CI runners](02-ci-runners.md) | the runner policy, its overrides, what the checks take, and [the two fleets it had until December 2026](../legacy/incredibuild-runners.md) |
| 3 | [Infrastructure as code](03-infrastructure-as-code.md) | the AWS side, on demand: Terraform modules, the Terragrunt layer, state, OIDC roles, plans on pull requests |
| 4 | [Runtime: one server](04-runtime.md) | the server the game runs on, how it's set up, what fails with one machine, and [how it ran on AWS until December 2026](../legacy/aws-eks.md) |
| 5 | [GitOps, promotion and previews](05-gitops-promotion-previews.md) | Argo CD from git, promotion by digest, a preview per pull request |
| 6 | [Observability, alerts and autoscaling](06-observability-alerts-autoscaling.md) | metrics, alerts with runbooks, the answer SLO, KEDA |
| 7 | [Security and policy](07-security-and-policy.md) | identities and roles, Kyverno, NetworkPolicies, pinning, scanning |
| 8 | [Cost controls](08-cost-controls.md) | a fixed price for the server, AWS at $0 while it's off, budgets and alerts, the cost model |
| 9 | [Many agents in parallel](09-many-agents.md) | sandboxed agents, `plat`'s checks, spend limits, what CI does under load |
| 10 | [Developer experience](10-developer-experience.md) | `plat`, mise, make, the local stack and kind |

The pictures: [runtime](../diagrams/runtime.svg), [delivery](../diagrams/delivery.svg), [CI runners](../diagrams/ci-runners.svg), [many agents](../diagrams/agents.svg), and [CI, runners and agents end to end](../diagrams/ci-end-to-end.svg). The older ones are with the legacy pages: [on AWS](../legacy/aws-eks.md), and [with a second CI fleet](../legacy/incredibuild-runners.md). How the parts connect: [architecture](../architecture.md). Why each choice was made: [the decisions](../adr/README.md).
