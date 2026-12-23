# Runbook: a resource breaks a golden-path policy

- **Alert(s):** [`PolicyViolation`](#policyviolation), from [`deploy/platform/alerts/policies.yaml`](../../deploy/platform/alerts/policies.yaml)
- **Service:** the platform: Kyverno and the policies in [`platform/policies`](../../platform/policies) (ADRs 0054, 0157, 0162)
- **Severity:** ticket (`warning`): most policies audit; the two image rules refuse, and then nothing ran
- **Last fired on purpose:** 2026-12-01, on kind: a suspended CronJob with an image by tag, firing within a minute for three policies (digest, resources, registries). The first try found that a policy's first violation never fired (the rule's second branch, below).

## What it means

Kyverno's admission controller checked a create or update against the golden path's policies and it failed one. What happened next depends on the policy:

- **One that audits** (ADR 0054): the resource was admitted anyway, and this alert is how anyone hears of it.
- **One of the two image rules**, `require-image-digest` and `restrict-image-registries` (ADR 0162): the pod, or the Deployment, Job or other controller asking for it, was refused, so it never ran. Something tried to run an image by tag, or from outside our registries, in `rarebit`: see [A pod is refused](#a-pod-is-refused). Everything in git passes both rules (`make deploy`), so in prod a `restrict-image-registries` refusal means someone ran something by hand: treat it as a security event first, like a `cluster-admin` binding.

Two kinds of rule:

- **Pods in `rarebit`:** image by digest and our registries (these two refuse), probes, resources, read-only root filesystem (ADR 0054).
- **Bindings to `cluster-admin`, in every namespace** (`restrict-cluster-admin-bindings`, ADR 0157): a ClusterRoleBinding or RoleBinding to the ClusterRole `cluster-admin` that isn't one of the platform's three (Kubernetes' `cluster-admin`, EKS's `eks:addon-cluster-admin`, kind's `kubeadm:cluster-admins`, each with its own subjects). With `resource_kind` `ClusterRoleBinding`, `resource_namespace` is empty. Treat it as a security event first: something gave an identity every permission in the cluster.

### PolicyViolation

It fires at the violation and resolves 10 minutes later; the PolicyReport in the resource's namespace keeps the record. Its labels say which policy (`policy_name`), what kind (`resource_kind`) and where (`resource_namespace`). One change can fire it for several kinds: a Deployment, then its ReplicaSet and Pods.

The background scans re-check every resource each pass and count old failures again, so the alert counts admission requests only: a new or changed resource.

Kyverno creates a policy's fail count with its first failure, already at 1, and `increase()` has no earlier sample to count from, so the rule also fires on a fail count that didn't exist 10 minutes before. One side effect: for 10 minutes after Prometheus restarts (its data is in an `emptyDir`), every admission failure since Kyverno started looks new, and fires again.

### A pod is refused

Something asked for a pod in `rarebit` whose image breaks an image rule, and Kyverno refused it: the object doesn't exist, so no PolicyReport names it. Kyverno checks the pod controllers' templates too (Deployments, ReplicaSets, StatefulSets, DaemonSets, Jobs, CronJobs), so the refusal lands where the image was written:

- **From git, through Argo CD:** the Application's sync fails with the policy's message (`kubectl -n argocd get application <name> -o yaml | yq '.status.operationState.message'`). It can't come from main: `make deploy` checks every image against both rules.
- **A controller's own pod** (the Postgres operator's, or a ReplicaSet created before the rule): its events say why, and a rollout stays at its old pods meanwhile.
  ```bash
  kubectl -n rarebit get events --field-selector reason=FailedCreate
  kubectl -n rarebit describe replicaset <name>   # or the Job
  ```
- **By hand** (`kubectl run`, `kubectl set image`, a manifest applied directly): the message comes back at once.
- **`kubectl debug`** on a pod in `rarebit`: the ephemeral container's image goes through both rules too (ADR 0165), so a tag such as `busybox:1.37` is refused. Debug with an image by digest that the registry rule accepts, or from a pod outside `rarebit`. Either way, pass `--profile=restricted`: the namespace's restricted Pod Security refuses `kubectl debug`'s default profile before Kyverno sees it.

The running pods keep running; only the new ones wait.

### Kyverno is down

All three of Kyverno's admission controller replicas are gone or don't answer. The two image rules' webhook fails closed (ADR 0162), so the API server refuses every new or changed pod in `rarebit`, and every write of a Deployment, ReplicaSet, StatefulSet, Job or CronJob there: a rollout, a restart, a scale-up, the migrate Job, a Postgres pod, an Argo CD sync of a service. The message names the webhook and a connection error, `failed calling webhook "vpol.validate.kyverno.svc-fail"`. Running pods keep running, and every other namespace is untouched: that webhook matches `rarebit` only, the other policies fail open, and Kyverno's own namespace and `kube-system` are outside every webhook, so Kyverno's pods can always start.

1. Why it's down (read-only):
   ```bash
   kubectl -n kyverno get pods -l app.kubernetes.io/component=admission-controller -o wide
   kubectl -n kyverno describe pod -l app.kubernetes.io/component=admission-controller | grep -A5 -E 'State|Events'
   kubectl -n kyverno logs deploy/kyverno-admission-controller --tail=50
   ```
   Usual causes: out of memory (its limit is 384 MiB), no room on any node, or its image not pulled. If its log shows `i/o timeout` or `dial tcp` to an address, its egress policy refused that call: Kyverno's pods may connect only to kube-dns, and to the private ranges on 443 and 6443, where the Kubernetes API is (`kubectl -n kyverno get networkpolicy kyverno-egress -o yaml`, `deploy/platform/kyverno-network`, #78). A Kubernetes API on another port, or a new destination Kyverno needs, is a reviewed change there, never a policy deleted by hand. Reverting that add-on doesn't remove the policy: the platform ApplicationSet keeps what an add-on deployed when its Application goes. So after a revert, a person deletes `kyverno-egress` (rule 2: `kubectl -n kyverno delete networkpolicy kyverno-egress`), and until then step 3 is the stopgap.
2. Fix that cause. Once one replica answers, the controllers retry on their own. A ReplicaSet backs off after each refusal, so its pods can take a few minutes more to appear.
3. **Only if Kyverno can't come back and the app needs a pod now** (a person's decision, rule 2): delete Kyverno's resource webhook configuration, `kubectl delete validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg`. Pods then start unchecked; Kyverno writes the configuration again when it starts, and its background scan reports anything that started meanwhile.

The same refusal, for good, follows Kyverno being uninstalled while its webhook configuration stays: its chart's cleanup hook is off (Argo CD owns it, ADR 0054). Delete the configuration the same way.

## Impact on players

None while the pods run. A refused pod means a rollout or a scale-up that doesn't happen; with Kyverno down, a game pod that dies isn't replaced until Kyverno is back.

A violation of a rule that audits has no direct impact either. A broken rule is a gap the golden path's checks (`make deploy`) should have caught: an image by tag can change under us, a pod without probes gets traffic before it's ready, one without limits can starve its node.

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
| An add-on chart | Its values in `deploy/platform/<addon>/values.yaml` (a PR). If the chart can't comply, the policy needs a scoped exception: a narrower match in the policy itself (a PR to `platform/policies`, reviewed by a code owner). A PolicyException won't do: Kyverno never applies one at admission, and its reports read them only from `kyverno` (ADR 0165), where the `policies` project syncs no namespaced object. |
| By hand | Revert it through git: Argo CD's self-heal puts back what it manages; anything else is deleted by whoever made it (state-changing, rule 2). |
| A refused pod that must run | Pin the image by digest and take it from our packages (`ghcr.io/levtovhaim/rarebit`, a main build from CI), or from one the registry rule lists; a new upstream registry is a PR to `platform/policies/restrict-image-registries.yaml`, reviewed by a code owner. |

## Verify

The PolicyReport shows `pass` for the resource, and no new `fail` results in the query above.

## Roll back or escalate

Nothing to roll back for a policy that audits: it changes nothing. Before one moves to Enforce (#82), it must have no violations for a while.

To stop an image rule refusing, a PR moves it back to `validationActions: [Audit]` with `failurePolicy: Ignore`; `make deploy` refuses that until its list of the policies that deny changes too, on purpose. Never by hand in the cluster: Argo CD puts the policy back.

## Prevention

`make deploy` checks the same rules on every render, so a violation from our chart means a gap in that test.
