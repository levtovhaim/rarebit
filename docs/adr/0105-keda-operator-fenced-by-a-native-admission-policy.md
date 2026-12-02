# 0105. KEDA's operator is fenced by a native admission policy: only its own APIService's and webhook's CA, and no Jobs

- **Status:** accepted; supersedes ADR 0101 in part (its first accepted risk: "KEDA's operator may patch every APIService and every ValidatingWebhookConfiguration")
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **KEDA's operator rotates its own certificate** (`--enable-cert-rotation`, `--enable-webhook-patching`): it writes the CA into the APIService `v1beta1.external.metrics.k8s.io`, which its metrics server serves, and into each webhook of the configuration `keda-admission`.
- **KEDA's chart grants that with no resource names** (`keda-operator-minimal-cluster-role`, bound cluster-wide): patch and update on **every** APIService and **every** ValidatingWebhookConfiguration. A compromised operator could point another aggregated API at its own service, or add a webhook to `keda-admission` that sees every Secret written in the cluster.
- **Its main ClusterRole, bound in `rarebit` and `keda`** (ADR 0101), includes `batch/jobs` create, for ScaledJobs. A Job in `rarebit` can mount every Secret there. We run no ScaledJob.
- ADR 0101 accepted the first as a risk; on review it is larger than written there.
- The chart offers no setting to narrow these rules, and RBAC can't say "only this field".
- ADR 0086 fences previews with a native ValidatingAdmissionPolicy: CEL the API server evaluates itself, no webhook to fail open.

## Decision

**`platform/policies/keda-operator-fence.yaml`**: a ValidatingAdmissionPolicy with a Deny binding, `failurePolicy: Fail`, deployed by the `policies` add-on in every environment. It matches create, update and delete of APIServices (and their subresources), validating and mutating webhook configurations, Jobs and CronJobs, **by the operator's service account only** (`system:serviceaccount:keda:keda-operator`). It allows:

- an **update** of `v1beta1.external.metrics.k8s.io` or `keda-admission`, nothing else;
- in which **only the CA changes**: `spec.caBundle` of the APIService; `clientConfig.caBundle` of each webhook, each paired with the webhook of the same name before it. The metadata stays as it was, but for what the API server keeps itself (`resourceVersion`, `managedFields`, `generation`);
- **no Job or CronJob**, anywhere.

The rules compare the objects key by key, so a field a later Kubernetes adds is held to "unchanged" too.

`make deploy` checks the binding (Deny), the failure policy (Fail), the kinds and operations it matches, its five rules, and that KEDA's chart still runs the operator as `keda/keda-operator`: a rename would leave the fence matching nobody.

## Alternatives considered

| Option | Why not |
|---|---|
| RBAC with `resourceNames`, through a post-render patch of the chart's ClusterRole | Narrows the names but not the fields: the operator could still rewrite its own webhook's rules or service. Argo CD's Helm source has no post-renderer; a kustomize wrapper around the chart is another layer to keep in step with KEDA's upgrades |
| cert-manager issues KEDA's certificates (`certificates.certManager`) | Another operator, whose cainjector needs the same rights on every APIService and webhook, more widely |
| Kyverno, Enforce | Its webhooks fail open when Kyverno is down (ADR 0054); and Kyverno's own webhooks aren't called for webhook configurations |
| Keep it as an accepted risk | The CA is the only write the operator needs, and the API server can hold it to that |

## Consequences

- **Good:**
  - A compromised operator can't re-point another aggregated API, add or widen a webhook, or run a Job that reads the namespace's Secrets.
  - KEDA's certificate rotation works as before: the one write it makes is the one allowed.
- **Bad / risks:**
  - **The operator's account and its two object names are in the rule.** A KEDA upgrade that renames either makes its certificate writes fail: the APIService turns unavailable once the old CA expires, the HPA can't read the game's metric and holds its size. `make deploy` checks the account; the names show in the operator's log and the runbook (`docs/runbooks/autoscaling.md`).
  - **A ScaledJob would need the rule changed** (Jobs are refused).
  - **Still accepted:** in `rarebit` the operator may change the `scale` of any Deployment or StatefulSet, and any HPA there (Redis included): an outage, not a privilege. Its images are pinned by digest.
- **Follow-ups:** none.

## How we'll know it was right

- On kind, as the operator's account (`kubectl --as`): the CA updates of its two objects pass; a change to anything else in them, any other APIService or webhook configuration, and a Job are refused. With the binding removed, the refused calls go through.
- KEDA restores a CA that was changed under it, its APIService is Available, the ScaledObject Ready, and the game scales up under a bots load.
