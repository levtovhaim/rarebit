# 0162. The image rules enforce, and their webhook fails closed, with three replicas of Kyverno's admission controller

- **Status:** accepted; supersedes ADR 0054 in part (Audit for the two image rules, the resource webhooks forced to fail open, one admission controller replica)
- **Date:** 2026-12-12
- **Deciders:** platform owner

## Context

- **ADR 0054 runs the golden path's rules in Audit:** a pod that breaks one is reported, never refused. Enforce comes policy by policy, once its report has stayed clean (#82).
- **The two image rules are the first candidates.** `require-image-digest` and `restrict-image-registries` match pods in `rarebit`. The chart's schema and `make deploy` already hold every image in git to both, so Enforce only stops what bypasses git: a `kubectl run`, a `kubectl set image` on a pod, a chart applied by hand.
- **Their reports are clean:**
  - prod's PolicyReports read 110 pass and 0 fail on 2026-12-11 at about 13:50Z, after #402 let Redis come from ECR Public;
  - kind's read 98 pass and 0 fail on 2026-12-12, after a `make kind-up` from zero on this change, with both rules denying: every Application Synced and Healthy, and every pod in `rarebit` passing both.
- **Kyverno's resource webhooks are forced to fail open** (`features.forceFailurePolicyIgnore`, ADR 0054). That overrides every policy: a policy on Deny would be skipped, without a word, whenever Kyverno is down or slow. Each ValidatingPolicy has its own `failurePolicy`, and its default is `Fail`.
- **Kyverno's admission controller runs one replica.** Every replica answers webhook calls; one of them, the leader, also writes the webhook configurations and certificates. Kyverno's documentation gives three as the minimum for a highly available admission controller.
- **Argo CD syncs Kyverno, the policies and the services in parallel** (ADR 0051). They converge by retrying: no add-on waits for another. So on a fresh cluster, `rarebit`'s pods may be created before Kyverno exists, while it starts, or after.
- **`platform/env.sh down` deletes things in `rarebit` and creates none.** It stops Argo CD, deletes the services, takes Postgres's last backup inside the running Postgres pod (a `Backup` object; the in-tree Barman runs in that pod), deletes Postgres, then Karpenter's nodes. Kyverno is never removed by itself: it goes with the cluster. kind is deleted whole.

## Decision

**The two image rules deny, and their webhook fails closed.** `require-image-digest` and `restrict-image-registries` get `validationActions: [Deny]` and `failurePolicy: Fail`. A pod in `rarebit` with an image by tag, or from outside the list, is refused. While Kyverno is down, no new or changed pod starts in `rarebit`, instead of starting unchecked.

**Every other policy says it fails open.** `require-probes`, `require-resources`, `require-read-only-root-filesystem` and `restrict-cluster-admin-bindings` stay on Audit and get `failurePolicy: Ignore`, so they behave as before: a Kyverno outage lets their requests through. Kyverno no longer forces every webhook to Ignore (`forceFailurePolicyIgnore` off), since that would override the two rules.

**Nothing outside `rarebit` waits for Kyverno.**

- The two rules match pods in `rarebit` and nothing else (a namespace selector on its name). Kyverno registers every policy that fails closed on one webhook, `vpol.validate.kyverno.svc-fail`, and puts their namespace selector on it (read on kind: `kubernetes.io/metadata.name: rarebit`, with `kube-system` and `kyverno` left out). So the API server never asks Kyverno about another namespace's objects: not Argo CD's, the operators', CoreDNS's or Karpenter's. Because the webhook is shared, a third policy that fails closed, with another selector, would change what it covers; `make deploy` keeps the set to these two.
- Kyverno also generates each rule for the pod controllers (Deployments, ReplicaSets, StatefulSets, DaemonSets, Jobs, CronJobs: the same webhook lists them). A Deployment in `rarebit` whose template breaks a rule is refused at its own write, so Argo CD's sync shows the message instead of a ReplicaSet failing quietly. While Kyverno is down, those writes in `rarebit` are refused too, and Argo CD retries them.
- Kyverno's own namespace and `kube-system` are outside every webhook Kyverno registers (`config.excludeKyvernoNamespace`, and the chart's default selector). Kyverno's pods can always start, whatever a policy says, so an outage can end on its own.

**Three replicas of the admission controller, with a PodDisruptionBudget.**

- `replicas: 3`, spread over the nodes when it can (the chart's preferred anti-affinity), so a node drain, a restart or a crash leaves replicas answering.
- `minAvailable: 1`: a drain or a Karpenter consolidation keeps one replica serving. Not `maxUnavailable: 1`: in the teardown, the nodes go away and evicted replicas may have nowhere to start, and a budget that waits for them would hold each drain until Karpenter's 10-minute limit.
- `unhealthyPodEvictionPolicy: AlwaysAllow`: a replica that isn't ready never holds up a drain.
- The background, reports and cleanup controllers stay at one replica: they don't answer webhooks.
- Seen on kind (2026-12-12): with the host's CPU saturated, the API server answered slowly, and every controller that holds a leader lease restarted again and again, Kubernetes' own scheduler and controller manager included. Two of the three admission replicas restarted at different moments; the third answered throughout, and no request in `rarebit` failed on the webhook. With one replica, each of those restarts would have refused `rarebit`'s pods for as long as it took.

**Why nothing deadlocks:**

| When | What happens |
|---|---|
| `env.sh up`, before Kyverno registers the webhook | There is no webhook: `rarebit`'s pods start unchecked. They come from git, where `make deploy` checked every image against both rules. The background scan reports them once Kyverno runs. |
| Kyverno starting, or restarting later | The webhook exists and fails closed: a pod in `rarebit` is refused until a replica answers, and its controller retries with a backoff. Kyverno's own pods are outside the webhook, so they start. Argo CD and the operators are outside it too. |
| `env.sh down` | After the services are deleted, nothing in `rarebit` needs a new pod: the backup runs inside the running Postgres pod. Draining Karpenter's nodes evicts Kyverno's replicas down to one, and Karpenter's `terminationGracePeriod` (10 minutes) bounds any drain. |
| Kyverno removed while its webhook configuration stays | Every new pod in `rarebit` is refused for good, since the chart's cleanup hook is off. Nothing does this today (preserved Applications, a cluster deleted whole); the runbook says how to delete the configuration. |

**`make deploy` holds all of this** (`deploy/test/render.sh`):

- every ValidatingPolicy is alone in its file, and is either Deny with Fail, or Audit with Ignore;
- the policies that deny are exactly the two image rules, and each matches pods in `rarebit` only, with nothing else in its spec that could switch it off or narrow it at admission (a match condition, an exclusion, admission evaluation turned off);
- in each environment, Kyverno's admission controller has three replicas or more, the budget above, `--forceFailurePolicyIgnore=false`, and both namespaces outside its webhooks;
- every image a pod in `rarebit` would run, in each environment with the policies, passes both rules as the policies write them. That is each service as Argo CD renders it there (kind's images from its local registry), Postgres's image, and the CloudNativePG operator's image, which every Postgres pod runs as an init container. The check reads each rule's `i.matches` and `i.startsWith` terms from the policy, and fails on any rule it can't read that way.

## Alternatives considered

| Option | Why not |
|---|---|
| Deny with the webhooks still failing open | A Kyverno outage would skip the rules without a word, and the point of Deny is that they always hold |
| Kubernetes' own ValidatingAdmissionPolicy for the two rules, or Kyverno generating one from each (`spec.autogen.validatingAdmissionPolicy`) | The API server would check them itself, with no webhook to fail. But a native policy keeps no report of what already runs, so the rule would live twice (a native policy to deny, Kyverno's to report); a generated one is an object Kyverno writes outside Argo CD, which `make deploy` can't see. Worth trying on kind before more policies enforce. |
| Two replicas | Kyverno's documentation supports three as the minimum for high availability |
| A budget of `maxUnavailable: 1` | It would hold the teardown's drains whenever evicted replicas have no node to go to |
| The registry rule's per-environment list, and one namespace for PolicyExceptions, first (#433) | Neither blocks this step: Deny already refuses every registry outside today's list, and a PolicyException can exempt a pod from an audit policy today just as from a denying one. Until #433, the list's two gaps stay (any AWS account's ECR in eu-central-1, and kind's registry, which nothing serves on prod's nodes, in every environment), and Kyverno accepts a PolicyException from any namespace. |
| All the policies to Enforce at once | The issue moves them one at a time, each once its report is clean |

## Consequences

- **Good:**
  - An image by tag, or from another registry, can't run in `rarebit` as a pod's container or init container, even when it bypasses git (an ephemeral container still can: below).
  - A Kyverno outage can't skip the two rules.
  - The other policies behave as before.
- **Bad / risks:**
  - **While all three replicas are down, no new or changed pod starts in `rarebit`:** a rollout, a restart, a KEDA scale-up, the migrate Job, a Postgres pod, or a label the operator changes on one. Running pods keep running. After Kyverno is back, a ReplicaSet's backoff can delay its pods by a few minutes (runbook: Kyverno is down).
  - **Every pod create and update in `rarebit` waits on a webhook call,** up to Kyverno's 10-second timeout.
  - **`kubectl debug` isn't refused:** it adds an ephemeral container through the `pods/ephemeralcontainers` subresource, which the two rules don't match (they list `pods`). The background scan reports it, as before. Once a pod has one with a refused image, Kyverno refuses every later update of that pod, its labels included, until the pod is replaced. Matching the subresource too is a follow-up (#433).
  - **A refused pod leaves no PolicyReport,** since it never existed: its controller's events say why. The `PolicyViolation` alert still fires, since Kyverno counts the failed admission (seen on kind: refused server-side dry runs counted, and the alert fired within 75 seconds).
  - **Cost:** two more replicas request 100m CPU and 256 MiB in all (50m and 128 MiB each, a 384 MiB limit).
- **Follow-ups:**
  - the registry rule's per-environment list (the account's ECR only, its main repositories only, and kind's registry only on kind), one namespace for PolicyExceptions, and the two rules on `pods/ephemeralcontainers` (#433);
  - the next policies to Enforce, one at a time, each with its own `failurePolicy` (#82);
  - a native or generated ValidatingAdmissionPolicy, tried on kind, for the rules that enforce.

## How we'll know it was right

- Every `make kind-up` and `plat env up` ends with every Application Synced and Healthy, and the PolicyReports in `rarebit` show 0 failures.
- No pod from git is ever refused; a pod that is refused came from outside git.
- Kyverno's admission controller keeps at least one replica ready through node drains and the nightly teardown, and the teardown takes no longer than before.
