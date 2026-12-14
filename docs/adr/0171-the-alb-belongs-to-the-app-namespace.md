# 0171. The ALB belongs to the app namespace: its Ingress class admits only `rarebit`, in group `rarebit`

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner

Part of #72. Narrows the one ALB of [0045](0045-one-helm-chart-for-every-service.md) (every Ingress in IngressGroup `rarebit`, CLAUDE.md rule 6) to the namespace Argo CD deploys the services into.

## Context

- **An IngressGroup spans namespaces.** The controller puts every Ingress that names group `rarebit` on the one ALB, whatever its namespace. Nothing tied the group to `rarebit`: the chart rendered class `alb` and an empty IngressClassParams, which the class didn't even reference.
- **So any namespace could reach the ALB.** An Ingress of class `alb` in any namespace, with the group's name, would join it, add its rules to the shared listeners, and could take a host or a path from the game or the web UI (`group.order` decides who wins). Whoever can write an Ingress anywhere in the cluster could do it: an add-on's chart, a preview on a cluster that has the controller, a hand-made object.
- **Who writes Ingresses of class `alb` today:** only the shared chart, for the game and the web UI, in `rarebit` (`make deploy` checks it). The services' project writes only in `rarebit`; the platform's projects and the add-ons' charts can write Ingresses elsewhere. Previews write theirs in `pr-*` namespaces, of Traefik's class: only kind takes previews. Previews in AWS ([0080](0080-a-hostname-per-preview.md), not built) would put theirs on the same ALB, in group `rarebit`.
- **What the controller offers** (v3.6.3, read from its source and docs):
  - IngressClassParams' `namespaceSelector`: the controller won't reconcile an Ingress of the class outside the namespaces it selects. Its admission webhook doesn't check this (it loads the class without its parameters), so such an Ingress is admitted, then skipped, with no event.
  - IngressClassParams' `group.name`: every Ingress of the class belongs to that group, and takes priority over the Ingress's own `group.name` annotation.
  - Once the class references parameters, an Ingress that was already in the group and turns invalid (its namespace no longer selected) stops the whole group's reconcile, rather than being removed from the ALB. The controller's comment: the class may have been changed by accident.

## Decision

- **The chart's IngressClassParams get a spec** (`deploy/platform/aws-load-balancer-controller/values.yaml`), and the chart then links class `alb` to them:
  - `namespaceSelector` on `kubernetes.io/metadata.name: rarebit`, the label the API server sets to each namespace's name. Nobody can give another namespace that label's value;
  - `group.name: rarebit`, the group the shared chart's Ingresses name, so the ALB stays the same one.
- **`make deploy` holds it** (`deploy/test/render.sh`), in each environment with the controller:
  - the class and its parameters pass kubeconform, the parameters against their CRD's schema (`deploy/test/schemas/elbv2.k8s.aws`);
  - the environment's Ingresses name one class and one group; that class is the only one of the ALB controller in all its add-ons, and it links the parameters;
  - the parameters select exactly the namespace Argo CD deploys the services into (`deploy/argocd/apps/services.yaml`), and put every Ingress of the class in the services' group.
- **The chart's Ingresses keep their `group.name` annotation:** the same value, and the check above ties the two together.

## Alternatives considered

| Option | Why not |
|---|---|
| A Kyverno or native admission policy refusing Ingresses of class `alb` outside `rarebit` | Refuses at admission, which the controller's own check doesn't; but it's one more policy to keep, and the controller's parameters already keep such an Ingress off the ALB. A good second layer if Ingresses outside `rarebit` ever need refusing outright |
| An IngressClass per namespace, each with its own group | One ALB per group, against rule 6; and there's only one namespace to serve |
| The controller watching only `rarebit` (`watchNamespace`) | It would also stop watching the Services and Pods it needs elsewhere, and a chart setting it can't be checked as precisely |
| Leave it to RBAC | The platform's projects and the add-ons' charts can write Ingresses outside `rarebit`, as they must for their own objects |

## Consequences

- **Good:** only the game's and the web UI's Ingresses, in `rarebit`, reach the ALB; an Ingress of class `alb` elsewhere is skipped, and its `group.name` annotation can't put it in the group. $0.
- **Bad / risks:**
  - **skipped quietly:** an Ingress outside `rarebit` is admitted and gets no event, only no address. A new service in another namespace that needs the ALB would look stuck until someone reads this ADR (`make deploy` refuses the change first: one class, one group, one namespace);
  - **changing the selector or the group with the ALB up** can stop the whole group's reconcile, if an Ingress already in it falls outside: the ALB keeps working as it was, but changes to the game's and the web UI's Ingresses wait. Change it while prod is down, or fix it back;
  - **not yet seen in prod:** the next `up` proves it (runbook `eks.md` → Verify → The ALB belongs to the app namespace).
- **Previews in AWS** ([0080](0080-a-hostname-per-preview.md), not built) can't join the ALB as planned: their Ingresses are in `pr-*` namespaces. When they're built, the parameters select those namespaces too, by a label only the previews' base sets (a selector can't match a name's prefix), and `make deploy`'s check follows; or they get a class of their own.
- **Follow-ups:** none planned. If an Ingress outside `rarebit` should be refused outright, a native admission policy is the place (Alternatives).

## How we'll know it was right

- At the next `up`: class `alb` names the parameters, the parameters select `rarebit` and group `rarebit`, the game's and the web UI's Ingresses have the ALB's address, and the bots' game through the ALB is `ok`.
- A probe Ingress of class `alb` in `default` gets no address, while the game's and the web UI's keep theirs.
