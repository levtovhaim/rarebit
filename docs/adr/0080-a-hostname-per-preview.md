# 0080. Each preview has a hostname of its own, under a preview domain that never serves production

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- The web UI works under any path prefix (ADRs 0026, 0027), so previews could be `/pr-12/` on one shared hostname. But one origin shares browser storage and trust (#53):
  - the player's seat and resume token (`rarebit.seat` in `localStorage`) would cross from one environment to another;
  - a preview's JavaScript, built from a pull request, runs on the same origin as the others, so it can read their tokens, and its WebSockets pass the other environments' `ALLOWED_ORIGINS` check.
- On the production hostname, that would expose production to any pull request.
- kind is reached on `127.0.0.1:8090`. Prod has no domain of its own yet: players use the ALB's AWS hostname, which changes with each `plat env up`.

## Decision

- **One hostname per preview: `pr-<number>.<preview domain>`**, an origin of its own, so its storage and its `ALLOWED_ORIGINS` are its own.
- **The preview domain is a cluster setting**, `rarebit/preview-origin` on the cluster's Argo CD Secret (ADR 0051), written by its bootstrap as a pattern, e.g. `http://*.preview.localhost:8090`. The previews ApplicationSets put `pr-<number>` in place of the `*`. It is never a domain that serves production.
- **On kind: `*.preview.localhost:8090`.** Any name under `.localhost` is the local machine (RFC 6761): browsers and curl resolve it without DNS, and Traefik routes by host.
- **The preview's Ingress comes from its base** (`deploy/preview`, rendered from the cluster's own branch, ADR 0081), with the host always set. It routes `/socket.io` to the game and the rest to the web UI. A pull request's own commit can't route a host: its project refuses an Ingress.
- **In AWS (not built yet):** a domain delegated to Route 53, a wildcard ACM certificate, and the same host rules joining IngressGroup `rarebit` on the shared ALB, ahead of production's paths (`group.order` 5), so no new load balancer (rule 6). Until such a domain exists, prod's cluster takes no previews (its Argo CD Secret has no `rarebit/previews` label).

## Alternatives considered

| Option | Why not |
|---|---|
| `/pr-<n>/` paths on the production hostname | Shares storage and origin checks with production (#53) |
| `/pr-<n>/` paths on a hostname that never serves production | Previews still share an origin with each other, and the web UI's storage would need keying by path |
| `<ip>.sslip.io`-style names for the ALB | An ALB's addresses change; AWS says not to rely on them |
| A second load balancer for previews | A new load balancer (rule 6), and still one origin unless it has a domain |

## Consequences

- **Good:**
  - a preview can't read production's or another preview's storage, and its game accepts only its own origin;
  - no DNS or certificate on kind.
- **Bad / risks:**
  - **Previews in AWS wait for a domain.** Until then, previews run on kind only, which GitHub-hosted runners can't reach.
  - Plain HTTP on kind, like the rest of kind.
- **Follow-ups:** a preview domain for AWS (Route 53 zone, ACM wildcard, the cluster settings, and the network policy's ingress from the ALB), when one is bought.

## How we'll know it was right

- A preview answers on `http://pr-<n>.preview.localhost:8090` and production's origin is never in its `ALLOWED_ORIGINS`.
- Two previews open side by side in one browser keep separate seats.
