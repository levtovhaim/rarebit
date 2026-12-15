# 0165. PolicyExceptions only from Kyverno's namespace, and the image rules on kubectl debug

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner
- **Supersedes in part:** [0054](0054-policies-as-code-with-kyverno-audit-first.md) (the image rules don't match `pods/ephemeralcontainers`)

## Context

[ADR 0162](0162-the-image-rules-enforce-and-fail-closed.md) made the two image rules, `require-image-digest` and `restrict-image-registries`, refuse pods in `rarebit`. It left three follow-ups (#433). This ADR settles two of them.

**PolicyExceptions.** Kyverno's chart was on its defaults: `features.policyExceptions.enabled: false` and no namespace. In Kyverno v1.20.0's source, the two settings mean different things to its controllers:

- The admission controller compiles a ValidatingPolicy with its exceptions only when `--enablePolicyException` is true. So no PolicyException lets a pod through at admission today.
- The reports controller's background scan reads `policies.kyverno.io` PolicyExceptions without looking at that flag. It reads them from `--exceptionNamespace`, or from every namespace when the flag is empty. So a PolicyException written in any namespace could turn a pod's `fail` into a `skip` in the PolicyReports, the record the audit policies rely on.

**kubectl debug.** An ephemeral container is added through the `pods/ephemeralcontainers` subresource. The two rules matched `pods` only, so an image by tag, or from another registry, could run in a pod in `rarebit` that way. The background scan reported it afterwards; admission never saw it. ADR 0054 said Kyverno couldn't match the subresource. Kyverno v1.20.0 can, and its autogen, which writes the rules for Deployments, Jobs and the other pod controllers, accepts `pods` and `pods/ephemeralcontainers` together in one rule.

## Decision

- **PolicyExceptions stay off at admission, and come only from `kyverno`.** `deploy/platform/kyverno/values.yaml` sets `policyExceptions.enabled: false`, so the default can't change under us, and `namespace: kyverno`. Then the background scan reads exceptions from Kyverno's own namespace only. No app or preview writes there: of Argo CD's projects, only `platform` and `policies` have it as a destination, and `policies` syncs no namespaced object.
- **The image rules match `pods/ephemeralcontainers`.** The subresource joins `pods` in the same rule, with the same operations. The `images` variable already lists ephemeral containers, so the same expression decides. The pod controllers' generated rules are unchanged.
- **The reports controller may read `pods/ephemeralcontainers`.** Kyverno checks a background policy's resources as written, name by name, so without it both rules would be marked not ready (`RBACPermissionsGranted` false) and the policies app Degraded. It's the same Pod object the chart's roles already read. The order of the two syncs doesn't matter here: the new `--exceptionNamespace` flag rolls the admission controller, which computes every policy's status when it starts, after the new role is in place.
- **`make deploy` keeps both.**
  - Each of the admission, background and reports controllers runs with exactly `--enablePolicyException=false --exceptionNamespace=kyverno`, in every environment.
  - Each denying policy matches `pods` and `pods/ephemeralcontainers` in `rarebit`, and nothing else.
  - The reports controller may get, list and watch every resource a background policy names (the check from ADR 0157's fix), now `pods/ephemeralcontainers` among them.

## Consequences

- `kubectl debug` in `rarebit` works only with an image the two rules accept: by digest, from our registries or one of the pinned upstream ones. A tag such as `busybox:1.37` is refused at admission.
- A PolicyException outside `kyverno` has no effect anywhere. One inside `kyverno` affects only the PolicyReports. Exempting a pod at admission would take `enabled: true`, a change to this file that `make deploy` refuses until its check changes with it.
- The cleanup controller gets neither flag from the chart, so it runs on Kyverno's default, off. It passes that flag along with its exceptions.
- Left from #433: the registry rule's list per environment. It still accepts any AWS account's ECR in eu-central-1, the PR repositories as well as the main ones, and kind's registry in every environment.
