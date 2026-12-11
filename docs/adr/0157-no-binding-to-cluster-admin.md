# 0157. No binding to cluster-admin: a Kyverno policy for every namespace, and the render test for what Kyverno doesn't see

- **Status:** accepted
- **Date:** 2026-12-10
- **Deciders:** platform owner

## Context

- **`cluster-admin` is every permission in the cluster.** A ClusterRoleBinding to it, or a RoleBinding to it in a namespace, outranks every other guard: the AppProjects' kinds, the native fences (ADRs 0086, 0105, 0118) and the Kyverno policies (ADR 0054).
- **Who can write a binding:** Argo CD, for the projects whose kinds include ClusterRoleBinding or RoleBinding (`platform`, `karpenter`, `keda`, `logging`), so a chart change can; the operator with `kubectl`; and EKS.
- **What binds it today** (read on prod, 2026-12-10, read-only): two ClusterRoleBindings and no RoleBinding.
  - `cluster-admin`, to the group `system:masters`: Kubernetes' own, which the API server recreates at start.
  - `eks:addon-cluster-admin`, to the user `eks:addon-manager`: EKS installs its managed add-ons with it.
  - kind also has kubeadm's `kubeadm:cluster-admins`, to the group of its admin kubeconfig (kubeadm 1.29 and later).
- **ADR 0054's policies match pods in `rarebit` only.** Kyverno never checks the `kube-system` and `kyverno` namespaces: its resource filters (`[*/*,kube-system,*]`) and its webhooks' namespace selector leave them out. Its resource webhooks fail open while it's down.

## Decision

**`platform/policies/restrict-cluster-admin-bindings.yaml`, a Kyverno ValidatingPolicy:**

- **Matches** the create and update of every ClusterRoleBinding and RoleBinding, in every namespace, whose role is the ClusterRole `cluster-admin`. A match condition sends only those to Kyverno.
- **Allows three bindings, each by its name and its exact list of subjects:** `cluster-admin` (`Group:system:masters`), `eks:addon-cluster-admin` (`User:eks:addon-manager`) and `kubeadm:cluster-admins` (`Group:kubeadm:cluster-admins`). The same name with one more subject, or another subject, is refused like a new binding.
- **Checks in the background too,** so the bindings that already exist show in the reports: a ClusterRoleBinding in the ClusterPolicyReport, a RoleBinding in its namespace's PolicyReport.
- **Starts in Audit** (ADR 0054). It moves to Deny in its own change, once its reports on prod and on kind hold no failure.

**`make deploy` refuses any rendered binding to cluster-admin,** in every namespace: every service, add-on, folder, preview base and Argo CD's own chart (`deploy/test/render.sh`). That covers `kube-system` and `kyverno`, which the policy can't see, for everything that reaches the cluster from git. The same test checks the policy's match, its match condition, its three allowed bindings and their subjects, and its action.

## Alternatives considered

| Option | Why not |
|---|---|
| A native ValidatingAdmissionPolicy, like the fences | Sees every namespace and can't fail open, but has no background scan: nothing would show the bindings that already exist (ADR 0054). A later option once the policy is in Deny, below |
| Kyverno's generated ValidatingAdmissionPolicy (`autogen.validatingAdmissionPolicy`) | One file for both, but the generated policy is Kyverno's, not git's, and needs Kyverno's admission controller allowed to write admission policies: a change to Kyverno's own permissions, for later |
| Allow the system bindings by name only | A changed subject on one of them would pass |
| Refuse every ClusterRole with `*` on `*`, too | A wider rule than asked; the operators' charts make broad roles of their own. Not now |
| Deny from the start | kind's binding isn't confirmed on a running cluster yet, and nobody has seen what EKS writes to its own over time |

## Consequences

- **Good:**
  - A binding to cluster-admin by anything but the platform shows in a report, and in Deny is refused, whoever writes it.
  - `make deploy` refuses one from git before it merges, in the namespaces Kyverno doesn't see too.
  - Kyverno's PolicyViolation alert covers it: a new failing binding fires it (`docs/runbooks/policy-violations.md`).
- **Bad / risks:**
  - **Audit refuses nothing.** Until it moves to Deny, a binding is only reported.
  - **Kyverno doesn't see `kube-system` or its own namespace,** and fails open while it's down. A RoleBinding made by hand there passes, unreported. From git, the render test covers them.
  - **A new system binding** (a Kubernetes, EKS or kind upgrade that adds one, or renames one) is reported, and in Deny refused, until it's added here. The report names it.
- **Follow-ups:**
  - Deny, once the reports hold no failure on prod and on kind;
  - a native twin of the rule, for `kube-system` and for when Kyverno is down, if the report ever shows a need.

## How we'll know it was right

- On prod and on kind, the ClusterPolicyReport shows the system bindings passing and no failure.
- In Deny, a server-side dry run of a binding to cluster-admin (`kubectl create clusterrolebinding check --clusterrole=cluster-admin --user=nobody --dry-run=server`) is refused with the policy's message.
