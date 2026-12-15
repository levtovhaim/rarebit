# 0175. The ALB belongs to the app namespace: its Ingress class admits only `rarebit`, in group `rarebit`, and a native fence refuses the ALB's Ingresses everywhere else

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner

Part of #72. Narrows the one ALB of [0045](0045-one-helm-chart-for-every-service.md) (every Ingress in IngressGroup `rarebit`, CLAUDE.md rule 6) to the namespace Argo CD deploys the services into.

## Context

- **An IngressGroup spans namespaces.** The controller puts every Ingress that names group `rarebit` on the one ALB, whatever its namespace. Nothing tied the group to `rarebit`: the chart rendered class `alb` and an empty IngressClassParams, which the class didn't even reference.
- **So any namespace could reach the ALB.** An Ingress of class `alb` in any namespace, with the group's name, would join it, add its rules to the shared listeners, and could take a host or a path from the game or the web UI (`group.order` decides who wins). Whoever can write an Ingress anywhere in the cluster could do it: an add-on's chart, a preview on a cluster that has the controller, a hand-made object.
- **Who writes Ingresses of class `alb` today:** only the shared chart, for the game and the web UI, in `rarebit` (`make deploy` checks it). The services' project writes only in `rarebit`; the platform's projects and the add-ons' charts can write Ingresses elsewhere. Previews write theirs in `pr-*` namespaces, of Traefik's class: only kind takes previews. Previews in AWS ([0080](0080-a-hostname-per-preview.md), not built) would put theirs on the same ALB, in group `rarebit`.
- **What the controller offers, and where it stops** (v3.6.3, read from its source and docs):
  - IngressClassParams' `namespaceSelector`: the controller won't reconcile an Ingress of the class outside the namespaces it selects. Its admission webhook doesn't check this (it loads the class without its parameters), so such an Ingress is admitted, then skipped, with no event.
  - IngressClassParams' `group.name`: every Ingress of the class belongs to that group, and takes priority over the Ingress's own `group.name` annotation.
  - **The old `kubernetes.io/ingress.class: alb` annotation skips both.** The controller reads it before the class name, with no parameters, and takes the group from the Ingress's own `alb.ingress.kubernetes.io/group.name`. Its flag `--disable-ingress-class-annotation` only makes its webhook refuse *new* uses of the annotation; the reconciler still honors one that got in (before the controller ran, or while its webhook was down).
  - **The group's finalizer stops the whole group.** An Ingress that carries `group.ingress.k8s.aws/<group>` and whose class went wrong counts as a member the controller won't drop: it stops the group's reconcile (the controller's comment: the class may have been changed by accident). Anyone who can write an Ingress anywhere can set that finalizer at creation. The game's and the web UI's rules would freeze, and at teardown the controller wouldn't delete the ALB, so the network's destroy would hang on it.

## Decision

- **The chart's IngressClassParams get a spec** (`deploy/platform/aws-load-balancer-controller/values.yaml`), and the chart then links class `alb` to them:
  - `namespaceSelector` on `kubernetes.io/metadata.name: rarebit`, the label the API server sets to each namespace's name. Nobody can give another namespace that label's value;
  - `group.name: rarebit`, the group the shared chart's Ingresses name, so the ALB stays the same one.
- **The controller refuses new uses of the old annotation** (`disableIngressClassAnnotation: true`).
- **A native fence, `platform/policies/alb-ingress-fence.yaml`**, deployed with the other policies (kind and prod), like the previews', KEDA's and the global parameters' fences ([0086](0086-a-native-admission-fence-for-previews.md), [0105](0105-keda-operator-fenced-by-a-native-admission-policy.md), [0118](0118-prod-starts-its-own-nightly-teardown.md)). Outside `rarebit`, the API server refuses (Deny, and Fail when it can't decide) every Ingress created or updated, through the status subresource too (a status write resets only the spec, so it can still change annotations and finalizers):
  - with class `alb`;
  - with `kubernetes.io/ingress.class: alb`;
  - with any of the controller's annotations (`alb.ingress.kubernetes.io/`);
  - with any of its finalizers (`group.ingress.k8s.aws/`, `ingress.k8s.aws/`).

  An Ingress being deleted isn't checked, so its finalizer can always be removed; a create can't claim to be deleting, since the API server clears that field before validation. The fence holds before the controller exists and whatever its webhook does. The class's parameters stay as the controller's own second check.
- **`make deploy` holds it** (`deploy/test/render.sh`), in each environment with the controller:
  - the class and its parameters pass kubeconform, the parameters against their CRD's schema (`deploy/test/schemas/elbv2.k8s.aws`);
  - the environment's Ingresses name one class and one group; that class is the only one of the ALB controller in all its add-ons, and it links the parameters;
  - the parameters select exactly the namespace Argo CD deploys the services into (`deploy/argocd/apps/services.yaml`), and put every Ingress of the class in the services' group;
  - the controller runs with `--disable-ingress-class-annotation=true` and `--ingress-class` set to that class, each given once (a later one would override it);
  - the fence is compared whole, all but its messages, with the policy it must be: it denies, fails closed, matches every Ingress and Ingress status created or updated, spares only that same namespace and Ingresses being deleted, and refuses the class, the annotation, the annotations' prefix and the finalizers. A copy that matches less, spares more or refuses less fails.
- **The chart's Ingresses keep their `group.name` annotation:** the same value, and the check above ties the two together.

## Alternatives considered

| Option | Why not |
|---|---|
| The class's parameters alone | The old annotation and the group's finalizer go around them (Context) |
| A Kyverno policy instead of a native fence | Kyverno's webhook can fail open, and an outage would skip the check; a native policy has no webhook (ADR 0086) |
| An IngressClass per namespace, each with its own group | One ALB per group, against rule 6; and there's only one namespace to serve |
| The controller watching only `rarebit` (`watchNamespace`) | It would also stop watching the Services and Pods it needs elsewhere, and a chart setting it can't be checked as precisely |
| Leave it to RBAC | The platform's projects and the add-ons' charts can write Ingresses outside `rarebit`, as they must for their own objects |

## Consequences

- **Good:** only the game's and the web UI's Ingresses, in `rarebit`, reach the ALB. An Ingress for the ALB anywhere else is refused when it's written, and the controller would skip one that got in. $0.
- **Bad / risks:**
  - **one namespace, written twice:** `rarebit` is in the parameters and in the fence; `make deploy` checks both against the services' destination;
  - **changing the selector or the group with the ALB up** can stop the whole group's reconcile, if an Ingress already in it falls outside: the ALB keeps working as it was, but changes to the game's and the web UI's Ingresses wait. Change it while prod is down, or fix it back;
  - **not yet seen in prod:** the next `up` proves it (runbook `eks.md` → Verify → The ALB belongs to the app namespace).
- **Other ways to a load balancer stay open:** a Service of type `LoadBalancer` (the controller's NLBs, or EKS's own provider) and a TargetGroupBinding outside `rarebit` aren't refused yet; nothing in git makes one, and neither joins the group: a `LoadBalancer` Service makes a load balancer of its own. Follow-up: the same kind of fence for them (turning off the controller's service controller would still leave EKS's own provider).
- **A second IngressClass for the controller** (a class `alb2` with its own parameters naming group `rarebit`) would get past a fence keyed on the class name. Only the platform's project, already able to do anything in the cluster, can write classes; `make deploy` allows one class of the controller in git. Follow-up: a native rule refusing any class of the controller but `alb`, and any IngressClassParams but `alb`.
- **Previews in AWS** ([0080](0080-a-hostname-per-preview.md), not built) can't join the ALB as planned: their Ingresses are in `pr-*` namespaces. When they're built, the parameters and the fence admit those namespaces too, by a label only the previews' base sets (a selector can't match a name's prefix), and `make deploy`'s check follows; or they get a class of their own.

## How we'll know it was right

- On kind (the fence deploys there too): server-side dry runs in `default` of an Ingress with class `alb`, with the old annotation, with an `alb.ingress.kubernetes.io/` annotation, and with the group's finalizer are each refused by the fence; the same in `rarebit`, and a Traefik Ingress in `default`, are admitted.
- At the next `up`: class `alb` names the parameters, the parameters select `rarebit` and group `rarebit`, the controller runs with the annotation off, the game's and the web UI's Ingresses have the ALB's address, the bots' game through the ALB is `ok`, and the same dry runs are refused, with two more: a create that claims to be deleting, and a status write that adds the group's finalizer to an Ingress outside `rarebit` (`eks.md` → Verify).
