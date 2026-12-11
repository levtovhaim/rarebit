# 0160. Argo CD is reached only by port-forward: its own NetworkPolicies, both ways, and the admin login until SSO

- **Status:** accepted
- **Date:** 2026-12-10
- **Deciders:** platform owner

Part of #78's access hardening, before anyone besides the one operator can reach Argo CD. Supersedes, for Argo CD's namespace, the chart's policies that [0051](0051-argo-cd-deploys-each-environment-from-git.md) turned on and [0108](0108-prod-enforces-networkpolicies-with-the-vpc-cni.md) made prod enforce.

## Context

- **What prod had on 2026-12-10** (read from the cluster): the chart's own NetworkPolicies, ingress only. A default deny, Redis and the repo server open only to Argo CD's components, and the UI and API server's policy, `ingress: [{}]`, open to every pod in the cluster. The chart has no setting that narrows it. No policy limited egress: any Argo CD pod could connect anywhere.
- **What reaches the server:** nothing in the cluster calls it. No Ingress, no LoadBalancer or NodePort Service (none in the whole cluster), no ServiceMonitor, no SCM webhook. The operator uses `kubectl port-forward svc/argocd-server`, which `up` prints (`deploy/kind/kind.sh`, `platform/env.sh`). A port-forward arrives on the pod's loopback, which no NetworkPolicy filters (ADR 0108).
- **What Argo CD's components connect to,** from the chart's own policies and what each component does:
  - every pod: DNS;
  - the Kubernetes API: the application controller, the server, the ApplicationSet and notifications controllers, and the chart's Redis password Job (a Helm `pre-install,pre-upgrade` hook, so it also runs while the policies exist);
  - public HTTPS: the repo server (git on GitHub, the add-ons' Helm repositories, Karpenter's chart on `public.ecr.aws`), the ApplicationSet controller (GitHub's API for the pull requests that make previews, ADR 0080) and notifications (the previews' comments, ADR 0083);
  - Redis (6379): the controller, the server and the repo server;
  - the repo server (8081): the controller, the server and the two other controllers.
- **The API server's addresses are private:** prod's `kubernetes` Service is 172.20.0.1:443, its endpoints 10.40.x.x:443. kind's Service is 10.96.0.1:443, its endpoint the control-plane container on 6443.
- **The admin login is on:** `admin.enabled: true`, with its password in `argocd-initial-admin-secret`. There is no SSO yet. Anonymous access and exec in the UI are off.

## Decision

- **Argo CD's NetworkPolicies are ours, in `extraObjects` of `deploy/argocd/values.yaml`,** and the chart's are off (`global.networkPolicy.create: false`):
  - `argocd-deny-all`: every pod in `argocd`, both ways;
  - `argocd-dns`: every pod to `kube-dns`, 53 over UDP and TCP;
  - `argocd-kubernetes-api`: the five clients of the API, to the private ranges on 443 and 6443;
  - `argocd-public-https`: the repo server and the two controllers, to any address but the private, shared (100.64.0.0/10) and link-local ranges, on 443;
  - `argocd-redis` and `argocd-redis-clients`: into and out of Redis, 6379, for its three clients;
  - `argocd-repo-server` and `argocd-repo-server-clients`: into and out of the repo server, 8081, for its four clients.
- **Nothing in the cluster may connect to the UI and API server.** It stays a ClusterIP Service with no Ingress, reached only through `kubectl port-forward` by someone who already administers the cluster.
- **`make deploy` holds the set** (`deploy/test/render.sh`): the rendered policies, one line each, must equal the list above. No policy may admit anything to the server, and every component a policy names must be a pod the chart renders (after a chart upgrade renames one, its rules would match nothing).
- **The admin login stays until SSO, as an accepted risk.** To log in as admin, you first need the cluster's admin access entry (EKS) or kind's kubeconfig, to read the password and open the port-forward. That person can already change anything in the cluster, so the login adds no path. Disabling it now would leave no way into the UI before SSO exists.
- **Delivery:** these values are Argo CD's own, installed by each cluster's bootstrap. They reach kind at `make kind-up`. They reach prod at the next `plat env up`, or when the operator applies `infra/live/prod/gitops`. An Argo CD sync doesn't deliver them.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the chart's policies, and add ours for egress | The server's `ingress: [{}]` would still admit every pod: NetworkPolicies add up, and one that admits wins |
| `admin.enabled: false` now | No UI login at all until SSO: reading an Application's diff or a sync's error would mean `kubectl` only |
| SSO first (Dex with GitHub, or an OIDC provider) | An OAuth app, its secret in SSM, and Argo CD's RBAC to write: its own change, for a UI only one person reaches today |
| API server egress to any address on 443/6443 (like a preview's Postgres) | The application controller holds the widest rights in the cluster: limiting it to private addresses keeps it off the internet |
| An Ingress for the UI behind the shared ALB | Argo CD's login on the internet, before SSO and MFA |
| These policies as an add-on synced from git | The platform project would need a destination in `argocd`, so any add-on could write there: Argo CD's own namespace stays the bootstrap's |

## Consequences

- **Good:** a compromised pod elsewhere in the cluster can't reach the UI and API server, the repo server or Redis. A compromised Argo CD component can't reach anything private but the API server, or anything public but HTTPS. kind and prod run the same policies.
- **Bad / risks:**
  - **egress is new for Argo CD.** A path these policies miss stops a sync or a preview comment: the repo server's `connection timed out`, or a controller's `dial tcp … i/o timeout` in its log. The fix is a rule here. The stopgap is `kubectl -n argocd delete networkpolicy --all` (rule 2: a human runs it). Every policy has to go, since `argocd-dns` alone still closes egress for every pod. The next bootstrap puts them back;
  - **"private" is wide:** the five API clients may connect to any private address on 443 or 6443, not just the API server's. The policies are the same file for kind and prod, and the API server's addresses differ between the two;
  - **the API server's path on prod is new:** prod enforces NetworkPolicies with the VPC CNI's agent (ADR 0108), and no earlier policy there limited egress to the API. The next `up`'s checks are the proof (runbook `eks.md`, Verify);
  - **the admin password** is a long-lived secret in the cluster until SSO.
- **Follow-ups:** SSO, then `admin.enabled: false` and the initial admin secret deleted (#78). Kyverno's egress policy (#78).

## How we'll know it was right

- At the next `make kind-up` and `plat env up`, every Application is Synced and Healthy, a preview gets its comment, and the bootstrap's `helm upgrade` (with its Redis password hook) completes.
- From a game pod, a request to `argocd-server.argocd` times out. A port-forward to it still opens the login page.
