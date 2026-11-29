# 0054. The golden path's rules run in the cluster as Kyverno ValidatingPolicies, in Audit mode first, with the resource webhooks failing open

- **Status:** accepted
- **Date:** 2026-11-29
- **Deciders:** platform owner

## Context

- **The golden path's rules are checked before a merge:** the shared chart's schema and the render test refuse what breaks them (ADR 0045). Nothing checks what actually runs in a cluster. A `kubectl` change, an operator's own pods, or a chart outside the golden path can still break them.
- **A policy that blocks on its first day blocks things nobody has looked at yet.** Audit first, then Enforce once a policy's report is clean, lets each rule prove itself.
- **Kyverno 1.20 no longer runs its legacy policy kinds** (`ClusterPolicy`, `Policy`). It refuses new ones, and its chart blocks an install while any exist. The current kinds are in `policies.kyverno.io`, written in CEL, like Kubernetes' own ValidatingAdmissionPolicy.
- **Kyverno is an admission webhook.** If it's down and its webhooks fail closed, the API server refuses requests, Argo CD's syncs among them.
- **Kyverno's CEL can do more than read the object:** its libraries can call HTTP endpoints and read other resources.

## Decision

**Kyverno (chart 3.10.0, Kyverno v1.20.0) on kind, as an add-on** (`deploy/envs/kind/platform/kyverno.yaml`, values in `deploy/platform/kyverno/values.yaml`):

- **The webhooks that check resources fail open** (`forceFailurePolicyIgnore`): if Kyverno is down, the app's requests go through.
- **The webhooks for Kyverno's own kinds still fail closed:** policies and exceptions. While Kyverno is down, a policy change waits, and Argo CD retries it.
- **Its CRDs are never pruned by Argo CD:** deleting one would delete every policy and report of its kind.
- **One replica of each controller.**
- **No upgrade, migration or uninstall hooks:** Argo CD owns upgrades, and a kind cluster is deleted whole.
- **Every image by digest.**

**The rules are `ValidatingPolicy` objects in `platform/policies/`,** deployed by their own add-on and their own AppProject, which allows that kind and nothing else. Each one:

- **Matches pods in the app namespace,** `rarebit`. A container added with `kubectl debug` shows in the pod's spec, so the image rules report it at the next background scan; Kyverno can't scan the `pods/ephemeralcontainers` subresource itself.
- **Has `validationActions: [Audit]`:** a pod that breaks it is recorded in the namespace's PolicyReport, and nothing is refused.
- **Runs in the background too,** so the pods already running are checked, not only new ones.
- **Reads only the object in front of it:** the render test refuses a policy that calls Kyverno's `http.` or `resource.` functions.

**The five rules:**

| Policy | The rule |
|---|---|
| `require-image-digest` | every image, init and ephemeral containers' included, is `<tag>@sha256:<64 hex digits>` (CLAUDE.md rule 4) |
| `restrict-image-registries` | images come from our registries (ECR in eu-central-1, kind's local one), Docker Hub's official Redis, or CloudNativePG's Postgres and operator images |
| `require-resources` | CPU and memory requests, and a memory limit, on containers and init containers |
| `require-read-only-root-filesystem` | every container's and init container's root filesystem is read-only (rule 7), which the restricted Pod Security Standard doesn't cover |
| `require-probes` | a readiness and a liveness probe on every pod that isn't a Job's |

**Enforce is a later decision, per policy** (#82), once its report has stayed at 0 violations. The registry rule needs two changes first: it accepts any AWS account's ECR, since the account ID stays out of git, and it accepts kind's registry everywhere.

## Alternatives considered

| Option | Why not |
|---|---|
| OPA Gatekeeper | Rego is another language to learn and review; Kyverno's policies are Kubernetes objects, in CEL |
| Kubernetes' own ValidatingAdmissionPolicy | No background scan and no reports of what already runs; Kyverno's ValidatingPolicy uses the same CEL and adds both |
| Kyverno's legacy `ClusterPolicy` | Kyverno 1.20 doesn't run it |
| Enforce from the start | It blocks pods nobody has checked yet, and blocks Argo CD's syncs with them |
| Resource webhooks that fail closed | A Kyverno outage would stop every change to the app namespace, while the policies only audit |
| Policies for every namespace | The operators' own pods follow their charts' rules, not ours, and would only add noise |

## Consequences

- **Good:**
  - What runs in the app namespace is checked against the same rules as what's merged. A difference shows in its PolicyReport: `kubectl get policyreport -n rarebit`.
  - A Kyverno outage doesn't stop the app's pods: the resource webhooks fail open.
- **Bad / risks:**
  - **Audit doesn't stop anything:** a violation is only reported. Nothing alerts on a report yet (#85).
  - **A report keeps a result from a rule that no longer applies** until Kyverno's next background scan, hourly (runbook).
  - **Kyverno's own pods use about 0.2–0.3 GiB** on kind (218 MiB right after the install, 311 MiB two hours later, on 2026-11-29).
  - **The policies match the `rarebit` namespace only:** a new app namespace needs adding to them.
  - **Kyverno has no egress NetworkPolicy yet.** The render test keeps the policies from calling out, but a policy change in prod should not rely on review alone (#78).
- **Follow-ups:**
  - Enforce, policy by policy, once each report has stayed clean (#82);
  - an alert on new violations (#85);
  - Kyverno in prod, with an egress NetworkPolicy (#78).

## How we'll know it was right

- The app namespace's PolicyReport shows 0 violations, and a pod that breaks a rule shows up in it.
- A policy can move to Enforce without first fixing what already runs.
