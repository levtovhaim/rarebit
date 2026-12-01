# 0086. Previews are fenced by a native ValidatingAdmissionPolicy that checks what Argo CD writes into them

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- A preview's services render from the pull request's own commit (ADR 0081), so its chart can say anything. The `previews` project limits the kinds and the namespaces (`pr-*`), but not:
  - **which preview:** Argo CD honors a manifest's own `metadata.namespace`, so pull request A's chart could write a Deployment or a Service into `pr-B`, behind B's Ingress;
  - **a Service's type:** only the namespace's quota refuses LoadBalancer and NodePort, and a Service created in the moment between the namespace and its quota would be admitted;
  - **`externalIPs`** on a ClusterIP Service (CVE-2020-8554);
  - **labels:** a pod labeled `cnpg.io/cluster` gets the network policy's egress meant for Postgres, to any address on 443 and 6443;
  - **images:** any public image, by tag.
- Kyverno runs the golden path's rules in Audit mode, with webhooks that fail open (ADR 0054).
- Kubernetes 1.30+ has ValidatingAdmissionPolicy: CEL rules the API server evaluates itself, no webhook.

## Decision

- **`platform/policies/preview-fence.yaml`**: a ValidatingAdmissionPolicy with a Deny binding, `failurePolicy: Fail`, deployed by the `policies` add-on in every environment. Prod's cluster has no preview namespace, so nothing matches there.
- **It matches** create and update of any namespaced object in a namespace labeled `rarebit/preview`, written by Argo CD's application controller (`system:serviceaccount:argocd:argocd-application-controller`). The pods a Deployment starts, and what CloudNativePG makes, are other controllers' own and aren't checked. **Namespaced objects only, twice over:** `scope: Namespaced` on the rule, and a match condition that the request has a namespace. Kubernetes ignores a namespace selector for cluster-scoped objects. The first version had neither, and on kind it matched every CRD, ClusterRole and policy Argo CD wrote, refused them all, and so blocked its own update; it was undone by applying the fix as the cluster admin, whom it never matches. `make deploy` now checks both.
- **It requires:**
  - the object's owner in Argo CD's tracking annotation is the namespace's own preview, `pr-<n>` or `pr-<n>-base`;
  - a Service is ClusterIP with no `externalIPs`;
  - a workload's pod template carries no `cnpg.io/` label;
  - every container runs a pull request image from ECR (`rarebit/pr/<service>`) or Redis, by digest.
- **The quota gets a CPU ceiling** (8 cores, 1 per container by default, 2 at most): a pull request's code shares nodes with the other previews.

## Alternatives considered

| Option | Why not |
|---|---|
| Kyverno, Enforce for `pr-*` | A webhook that fails open when Kyverno is down (ADR 0054); and a second mode for one folder of rules |
| An AppProject per preview, its destination `pr-<n>` only | An ApplicationSet can't make AppProjects; something else would have to create and delete one per pull request |
| The network policy's API egress scoped to the API server's addresses | Cluster-specific addresses to carry into the chart, and it leaves the other gaps open |
| Render the services from the cluster's branch, not the pull request's | Previews would stop testing chart and values changes, half their point |

## Consequences

- **Good:**
  - a pull request can't reach into another preview, open a way in, or run someone else's image, whatever its chart says;
  - the API server enforces it, with no component to fail open.
- **Bad / risks:**
  - **Argo CD's tracking annotation is load-bearing.** Switching Argo CD to label tracking would make every preview write fail until the rule changes.
  - The controller's service account name is in the rule: an Argo CD installed under another name or namespace isn't fenced and isn't blocked.
  - The image rule allows Redis from Docker Hub by name: a pull request can run any version of it.
- **Follow-ups:** none.

## How we'll know it was right

- On kind, writes as Argo CD's controller into a preview namespace are refused for each case above, and a preview still comes up whole.
