# Runbook: a resource breaks a golden-path policy

- **Alert(s):** [`PolicyViolation`](#policyviolation), from [`deploy/platform/alerts/policies.yaml`](../../deploy/platform/alerts/policies.yaml)
- **Service:** the platform: Kyverno and the policies in [`platform/policies`](../../platform/policies) (ADRs 0054, 0157)
- **Severity:** ticket (`warning`): the policies audit, they don't block
- **Last fired on purpose:** 2026-12-01, on kind: a suspended CronJob with an image by tag, firing within a minute for three policies (digest, resources, registries). The first try found that a policy's first violation never fired (the rule's second branch, below).

## What it means

Kyverno's admission controller checked a create or update against the golden path's policies and it failed one. The policies are in Audit mode (ADR 0054), so the resource was admitted anyway: this alert is how anyone hears of it. Two kinds of rule:

- **Pods in `rarebit`:** image by digest, probes, resources, read-only root filesystem, our registries (ADR 0054).
- **Bindings to `cluster-admin`, in every namespace** (`restrict-cluster-admin-bindings`, ADR 0157): a ClusterRoleBinding or RoleBinding to the ClusterRole `cluster-admin` that isn't one of the platform's three (Kubernetes' `cluster-admin`, EKS's `eks:addon-cluster-admin`, kind's `kubeadm:cluster-admins`, each with its own subjects). With `resource_kind` `ClusterRoleBinding`, `resource_namespace` is empty. Treat it as a security event first: something gave an identity every permission in the cluster.

### PolicyViolation

It fires at the violation and resolves 10 minutes later; the PolicyReport in the resource's namespace keeps the record. Its labels say which policy (`policy_name`), what kind (`resource_kind`) and where (`resource_namespace`). One change can fire it for several kinds: a Deployment, then its ReplicaSet and Pods.

The background scans re-check every resource each pass and count old failures again, so the alert counts admission requests only: a new or changed resource.

Kyverno creates a policy's fail count with its first failure, already at 1, and `increase()` has no earlier sample to count from, so the rule also fires on a fail count that didn't exist 10 minutes before. One side effect: for 10 minutes after Prometheus restarts (its data is in an `emptyDir`), every admission failure since Kyverno started looks new, and fires again.

## Impact on players

None directly. A broken rule is a gap the golden path's checks (`make deploy`) should have caught: an image by tag can change under us, a pod without probes gets traffic before it's ready, one without limits can starve its node.

## Diagnose (first 5 minutes)

1. Which resource, and why (read-only):
   ```bash
   kubectl -n <resource_namespace> get policyreports
   kubectl -n <resource_namespace> get policyreport -o yaml | yq '.items[].results[] | select(.result == "fail") | [.policy, .resources[0].kind, .resources[0].name, .message]'
   ```
   A ClusterRoleBinding is cluster-scoped: its result is in the ClusterPolicyReport.
   ```bash
   kubectl get clusterpolicyreports -o yaml | yq '.items[].results[] | select(.policy == "restrict-cluster-admin-bindings") | [.result, .resources[0].kind, .resources[0].name, .message]'
   kubectl get clusterrolebinding <name> -o yaml   # its subjects, and who wrote it (.metadata.managedFields[].manager)
   ```
2. Where it came from: a service of ours (rendered by `deploy/charts/service`, so `make deploy` should have refused it), an add-on chart's own pod, or something applied by hand (`kubectl get <kind> <name> -o yaml | yq '.metadata.managedFields[].manager'`).
3. The count over the last hour, by policy:
   ```promql
   sum by (policy_name, resource_namespace) (increase(kyverno_validating_policy_results_total{result="fail", execution_cause="admission_request"}[1h]))
   ```

## Fix

| Source | Fix |
|---|---|
| A service of ours | A PR that fixes its values; then add the case to `make deploy` (deploy/test/render.sh), since it passed there. |
| A binding to `cluster-admin` | Don't widen the policy: bind a role with only what the identity needs. If it came from git, `make deploy` should have refused it (`deploy/test/render.sh`): find how it got past. By hand: whoever made it deletes it (state-changing, rule 2), then find out what used it (the API server's audit log). A new system binding after an upgrade (Kubernetes, EKS, kind): add it to the policy's `allowed` list with its exact subjects, in a reviewed PR (ADR 0157). |
| An add-on chart | Its values in `deploy/platform/<addon>/values.yaml` (a PR). If the chart can't comply, the policy needs a scoped exception (a PR to `platform/policies`, reviewed by a code owner). |
| By hand | Revert it through git: Argo CD's self-heal puts back what it manages; anything else is deleted by whoever made it (state-changing, rule 2). |

## Verify

The PolicyReport shows `pass` for the resource, and no new `fail` results in the query above.

## Roll back or escalate

Nothing to roll back: Audit mode changes nothing. Before a policy moves to Enforce (#82), it must have no violations for a while.

## Prevention

`make deploy` checks the same rules on every render, so a violation from our chart means a gap in that test.
