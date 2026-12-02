# 0108. Prod enforces NetworkPolicies with the VPC CNI's own network policy agent, in standard mode

- **Status:** accepted
- **Date:** 2026-12-02
- **Deciders:** platform owner

Closes, for prod, the accepted risk in [0100](0100-alerts-from-git-with-alertmanager-and-a-burn-rate-slo.md) ("in prod, any pod can reach Alertmanager's API") and the one in Argo CD's values (`defaultDenyIngress`, ADR 0051): both relied on NetworkPolicies that prod's network plugin didn't enforce (#222, part of #72).

## Context

- **Prod's VPC CNI add-on ran without `enableNetworkPolicy`:** the API server stored every NetworkPolicy and no node applied any. kind's network plugin (kindnet, kind 0.33.0) enforces them, so the policies were tested on kind and open in prod: on 2026-12-01 on kind, Alertmanager's policy refused a game pod (timeout) and admitted Grafana (200).
- **What prod gets** (rendered from `deploy/` as Argo CD syncs it, every add-on in `deploy/envs/prod/platform`, Argo CD's chart and every service): **7 NetworkPolicies, all ingress-only, none with egress rules:**
  - `monitoring/kube-prometheus-stack-alertmanager`: Alertmanager's pod admits Prometheus (9093, 8080), its config reloader (8080) and Grafana (9093);
  - `argocd/argocd-default-deny`: nothing comes into any pod in `argocd`, but what the next five admit;
  - `argocd/argocd-server`: from anywhere; `argocd-repo-server`: from the server and the application, notifications and ApplicationSet controllers (8081), metrics from any namespace; `argocd-redis`: from the server, the repo server and the application controller (6379); `argocd-application-controller` and `argocd-notifications-controller`: metrics from any namespace.
- **Everything else has no policy, so nothing changes for it:** `rarebit` (the game, the validator, Redis, Postgres, and the ALB's health checks to the game and web pods), `keda` (KEDA's metrics APIService, which the API server calls), `kyverno`, `external-secrets`, `cnpg-system`, `karpenter`, `aws-load-balancer-controller` (their webhooks), Prometheus, Grafana, and `kube-system`. A pod no policy selects accepts everything.
- **The paths that cross a policy, checked one by one:**
  - Prometheus → Alertmanager (alerts, and its scrape of 9093 and 8080): admitted. No ServiceMonitor scrapes Argo CD;
  - Grafana → Alertmanager (its data source, 9093): admitted;
  - Alertmanager runs one replica: no peer traffic on 9094;
  - Argo CD's components reach the repo server and Redis as the policies list; nothing calls the ApplicationSet controller (no SCM webhook, no scrape), so `default-deny` leaves it closed;
  - kubelet probes: "the only allowed connections into the pod are those from the pod's node and those allowed by the ingress rules" (EKS best practices guide, network security);
  - `kubectl port-forward` to Argo CD, Grafana or Alertmanager arrives on the pod's loopback, which no policy filters;
  - **the control plane** (the API server calling a webhook or an aggregated API in a pod) arrives from addresses outside every pod and namespace selector, and EKS's documentation doesn't say how the agent treats it. No policy in prod selects a pod the API server calls, so it isn't in the way today.
- **The add-on we pin, v1.22.4-eksbuild.14,** is past the 1.21 that EKS's user guide asks for, and its configuration schema (`aws eks describe-addon-configuration`) has `enableNetworkPolicy` and `NETWORK_POLICY_ENFORCING_MODE` (`standard` or `strict`). The nodes need a 5.10 kernel or later, which EKS's optimized Amazon Linux AMIs carry (the user guide; the runbook checks the nodes' `KERNEL-VERSION`). EKS runs the policy controller in its control plane; the add-on runs the node agent as a second container in `aws-node`.

## Decision

- **`infra/modules/eks` gives the `vpc-cni` add-on `enableNetworkPolicy = "true"`** (`local.vpc_cni_configuration`, tested in `tests/eks.tftest.hcl`). The cluster is made with it, before its nodes, on every `up`.
- **Standard mode, written down:** a new pod starts open and gets its policies within seconds. Strict mode would start every pod closed, and every pod without a policy of its own, all of rarebit's, would reach nothing, CoreDNS included.
- **The policies don't change:** they're the ones kind enforces already.
- **The next `up` proves it** (runbook `eks.md`, Verify): the node agent runs, a PolicyEndpoint exists for each policy, a game pod can't reach Alertmanager, Grafana can, and the game, the bots, KEDA's metrics API and Argo CD all still work.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the accepted risk until the app namespace has policies of its own (#72) | Alertmanager's API and Argo CD's repo server and Redis stay open to every pod meanwhile, and the policies tested on kind mean nothing in prod |
| Calico or Cilium for policy, on top of the VPC CNI | Another DaemonSet, version and set of CRDs to keep up, for what the add-on we already run does |
| Strict mode | Every pod without a policy would lose DNS and everything else: a policy for each one first |
| Security groups for pods | Per-pod ENIs: fewer pods per node, and a different model from kind's; NetworkPolicies are the same objects on both |

## Consequences

- **Good:** prod enforces the policies kind already proves; Alertmanager's API and Argo CD's internals are closed to the game's pods, the way the policies always said. $0: the node agent runs inside the `aws-node` DaemonSet already on every node.
- **Bad / risks:**
  - **not yet seen in prod:** the runbook's checks at the next `up` are the proof. If a path breaks, the fix is the policy or the add-on setting in git; `enableNetworkPolicy = "false"` and an apply of `prod/eks` turn enforcement off again;
  - **a policy for a pod the API server calls** (a webhook, KEDA's metrics adapter) would need to admit the control plane by address (the cluster's subnets), a path EKS doesn't document; such a policy needs its own proof on EKS first;
  - **the agent's limits:** at most 24 port and protocol pairs for one address range across all policies, and pods named alike (same prefix before the last dash) share one rule set (EKS user guide). Today's policies are far from either.
- **Follow-ups:** policies for `rarebit` itself (#72): the game, the validator, Redis and Postgres, which need the ALB's address ranges admitted for its health checks.

## How we'll know it was right

- At the next `up`: a game pod's request to Alertmanager times out, Grafana's gets `OK`, every Application is Synced and Healthy, and the bots' game through the ALB is `ok`.
- Prometheus still lists Alertmanager as active, and Watchdog still reaches it.
