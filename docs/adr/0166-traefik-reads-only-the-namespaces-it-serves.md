# 0166. Traefik reads only the namespaces it serves, and a preview's route on kind lives in preview-routes

- **Status:** accepted; supersedes ADR 0052 in part (Traefik's ClusterRole that reads Secrets in every namespace) and ADR 0081 in part (on Traefik, a preview's Ingress is no longer in its own namespace)
- **Date:** 2026-12-13
- **Deciders:** platform owner

## Context

- **On kind, Traefik's ClusterRole reads every Secret in the cluster** (chart traefik 42.4.1, Traefik v3.7.19, ADR 0052, #84). That includes Argo CD's admin password and its repository credentials, the previews GitHub App's private key (ADR 0083), Grafana's admin password and Postgres's logins. Traefik is the one pod that takes requests from outside the cluster, so it should hold the least.
- **What Traefik v3.7's Ingress provider reads** (`pkg/provider/kubernetes/ingress`, read at v3.7.19):
  - In each namespace it serves, or in every namespace when none is set: Ingresses, Services, EndpointSlices and Secrets, each through an informer. The Secrets informer starts whether or not any Ingress has TLS, and Traefik waits for every informer to sync before it builds any route. Without the right to list Secrets there, the wait never ends: no route at all, not just no TLS.
  - Cluster-wide: IngressClasses, to know which Ingresses are its own, and Nodes. Both are on unless `disableClusterScopeResources` is set.
  - With `disableClusterScopeResources`, no IngressClass is read, and an Ingress that names its class (`spec.ingressClassName`) is skipped: only the deprecated `kubernetes.io/ingress.class` annotation still works. Every Ingress we render names its class, in every environment.
- **The chart's two modes:** its default ClusterRole grants all of the above cluster-wide, Secrets included. `rbac.namespaced: true` writes a Role per namespace instead, and also sets `disableClusterScopeResources`, which would leave Traefik with no route either.
- **RBAC can't scope a cluster-wide list:** a Secret read in every namespace is one ClusterRole rule, and `resourceNames` doesn't apply to `list` or `watch`.
- **Previews on kind come and go** (ADRs 0080–0082): each is a namespace `pr-<number>` with its own Ingress, made from the cluster's branch (`deploy/preview`). A fixed list of namespaces can't name them, and Traefik reads its list once, at start.
- **On EKS the ingress controller is the AWS Load Balancer Controller**, and previews there would use the ALB. This is about kind.

## Decision

**Traefik serves two namespaces, and reads only those.** `providers.kubernetesIngress.namespaces` is `rarebit` (the app) and `preview-routes` (the previews' routes). The chart's RBAC is off, and `deploy/platform/traefik/values.yaml` holds Traefik's roles instead (`extraObjects`):
- a ClusterRole `traefik` with `list` and `watch` on IngressClasses and Nodes, nothing else;
- in each namespace it serves, a Role `traefik` with `list` and `watch` on Ingresses, Services, EndpointSlices and Secrets, and `update` on Ingresses' status;
- each bound to Traefik's ServiceAccount alone.

So Traefik can still read the Secrets of `rarebit`, which it serves: that's the floor with Traefik v3.7, which watches them anyway.

**A preview's route on Traefik lives in `preview-routes`.** `deploy/preview` renders, with class `traefik`:
- an Ingress `pr-<number>` in `preview-routes`, on the preview's own host, as before;
- its two backends there, Services `pr-<number>-game` and `pr-<number>-web` of type ExternalName, each the name of the preview's own Service: `game.pr-<number>.svc.cluster.local` and `web.pr-<number>.svc.cluster.local`, port 8080.

Traefik resolves the name and connects to the preview's Service, from its own namespace, which the preview's network policy already lets in (ADR 0081). Traefik allows ExternalName backends (`allowExternalNameServices`), which it reads only in its two namespaces. The route goes with the preview's base, like the rest of it. With class `alb`, the Ingress stays in the preview's namespace, on its own Services, as before.

**`preview-routes` is Traefik's.** The Traefik add-on makes the namespace (it exists before any preview, and only where Traefik runs), with restricted Pod Security; nothing runs in it.

**Traefik gets its own Argo CD project, `traefik`,** instead of `platform` growing destinations: `traefik`, `rarebit` and `preview-routes`, its chart's kinds (and its CRDs, which Argo CD installs from the chart though Traefik doesn't read them), and its own sync account, `argocd-sync-traefik`, that may bind and escalate only the roles named `traefik` (ADR 0156). `previews-base` may also write into `preview-routes`, and Services there.

**`make deploy` checks it** (`deploy/test/render.sh`):
- Traefik serves a list of namespaces, exactly `rarebit` and `preview-routes`; it reads IngressClasses (neither `disableClusterScopeResources` nor `disableIngressClassLookup`), allows ExternalName backends, and has no CRD provider;
- every rule of every role in its render, cluster-wide and per namespace, is exactly the list above, with a Role only in each namespace it serves; no ClusterRole reads Secrets (or every resource), and no role takes other roles' rules through an `aggregationRule`;
- each binding gives its role to Traefik's ServiceAccount alone, and outside its namespace it renders only those Roles and RoleBindings;
- the preview base's route, with `traefik`: one Ingress in `preview-routes`, its two ExternalName Services naming `game` and `web` in `pr-<number>` on their ports, and nothing else outside the preview's namespace; with `alb`, the Ingress in the preview's namespace and no Service;
- no render but a preview's base has an ExternalName Service.

## Alternatives considered

| Option | Why not |
|---|---|
| A ClusterRole without Secrets, every namespace still read | Traefik's Secrets informer never syncs, and it builds no route at all (Traefik v3.7.19's source; the chart cites traefik/traefik#7097 for why its namespaced Role keeps Secrets) |
| The chart's `rbac.namespaced: true` with a list of namespaces | It turns off the IngressClass lookup: every Ingress that names its class, all of ours, would be skipped. And a fixed list can't follow previews |
| Every preview namespace in Traefik's list | Traefik reads the list at start: each preview would need Traefik restarted with a new list, dropping every game in progress, from something that watches pull requests |
| A Role for Traefik in each preview, made by its base | Traefik still has to be told the namespace, so the same restart. With every namespace watched, it needs the cluster-wide right anyway |
| A small proxy in Traefik's namespace that maps `pr-<n>.preview.localhost` to `web.pr-<n>` | One more component and image to run and pin, and the routes (paths to services) written twice: in the preview's Ingress and in the proxy's config |
| Another ingress controller for kind | Each one we'd consider (ingress-nginx, archived; Envoy Gateway; Contour) also watches Secrets for TLS, and kind would stop matching what ADR 0052 chose |
| Keep the cluster-wide read as an accepted risk | Traefik takes outside requests, and the cluster holds the previews App's key: the read is worth removing when a few roles remove it |

## Consequences

- **Good:**
  - Traefik can't read Argo CD's, Grafana's, Kyverno's or the operators' Secrets, nor the previews App's key: only `rarebit`'s and `preview-routes`' (which has none).
  - Its rights are in this repository's values, checked rule by rule, instead of whatever the chart's next version grants.
  - Ingress class matching works as before, and the game's route doesn't change.
- **Bad:**
  - On kind, a preview's route is a hop longer: Traefik resolves the ExternalName in DNS for each new connection, and goes through the preview Service's ClusterIP rather than straight to its pods. Fine for a preview.
  - ExternalName backends are on: an ExternalName Service in `rarebit` or `preview-routes` could send Traefik's traffic to any host. Only the preview base renders one, checked by `make deploy` across every render. That check is at render time only: the Argo CD projects that may write a Service into `rarebit` (`services`, `keda`, `logging`, `traefik`) or `preview-routes` (`previews-base`, `traefik`) are trusted, and the pull requests' own `previews` project writes only into `pr-*` namespaces. Nothing at admission stops another writer, and Traefik's outbound traffic is not limited.
  - The routes of different previews share a namespace. Each is named after its pull request, rendered from the cluster's branch, never from the pull request.
  - A namespace Traefik should serve must be added to its list and get its Role, in the same change.
  - The chart's RBAC is ours to follow: a Traefik upgrade that reads a new kind shows up as a forbidden error in Traefik's log, and the check in `make deploy` has to follow.
- **Follow-ups:**
  - an admission policy for the two namespaces Traefik serves: no ExternalName Service in `rarebit`; in `preview-routes`, only a preview base's route, naming its own preview's Services;
  - an egress NetworkPolicy for Traefik: DNS, the API server, and the game and web pods it routes to;
  - if Traefik stops watching Secrets without TLS (traefik/traefik#7097), `rarebit`'s Role can drop them.

## How we'll know it was right

- `make kind-up` from zero: every Application Synced and Healthy, `make kind-smoke` plays a full game through Traefik, and `kubectl auth can-i list secrets` as Traefik's account is `no` in `argocd` and cluster-wide, `yes` in `rarebit`.
- A preview on kind opens on `pr-<number>.preview.localhost:8090`, through its route in `preview-routes`.
- Traefik's log has no forbidden error.
