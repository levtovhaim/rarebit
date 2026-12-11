# 0156. Each Argo CD project syncs as its own ServiceAccount

- **Status:** accepted
- **Date:** 2026-12-11
- **Deciders:** platform owner

Part of #78's access hardening. Builds on [0051](0051-argo-cd-deploys-each-environment-from-git.md) (the projects) and [0160](0160-argo-cd-reached-only-by-port-forward.md) (Argo CD's values as the bootstrap's).

## Context

- **Every sync runs as the application controller,** whose ClusterRole (the chart's) is `*` on `*`. The AppProjects limit what each project may deploy and where, but Argo CD enforces that itself: the API server sees one identity that may do anything, for every project.
- **Argo CD can impersonate** (a beta feature since 3.5; we run 3.6.3). With `application.sync.impersonation.enabled` in `argocd-cm`, each sync's writes run as the ServiceAccount the Application's project names for its destination (`destinationServiceAccounts`). Its documentation lists creating, updating and pruning objects, the deletes of an Application's finalizer, and actions from the UI. An Application whose project names no account for its destination fails its sync: Argo CD doesn't fall back to the controller unless told to (`application.sync.impersonation.enforced`, on by default). The controller still reads the cluster with its own account, for its cache.
- **The projects and what they write** (prod's Applications on 2026-12-10, and `make deploy`'s renders):
  - `root`: AppProjects and ApplicationSets, in `argocd`;
  - `platform`, `karpenter`, `keda`, `logging`: the add-ons, with CRDs, webhooks, and their controllers' roles and bindings;
  - `rarebit-platform`: the `rarebit` namespace, Postgres, the services' ExternalSecrets;
  - `policies`: Kyverno's and the cluster's admission policies;
  - `rarebit` and `previews`: the services, through the shared chart;
  - `previews-base`: a preview's namespace, quota, policies and Postgres.
- **RBAC guards against escalation.** Creating or updating a Role or ClusterRole needs every permission it grants, or `escalate` on it. A binding needs `bind` on the role it refers to. Both can be granted for named roles only. `bind` is checked against the binding's `roleRef`. `escalate` is checked against the name the request carries: a server-side apply (a PATCH to the object's URL) carries it, while a client-side create (a POST) doesn't. The platform ApplicationSet syncs every add-on server-side (`ServerSideApply=true`). The services and previews sync client-side, and write no RBAC.
- **The previews' fence** ([0086](0086-previews-are-fenced-by-an-admission-policy.md)) matches writes by the controller's username. With impersonation, a preview's writes carry its project's account, so the fence would stop checking them without a word.

## Decision

- **One ServiceAccount per project:** `argocd-sync-<project>` in `argocd`, in `extraObjects` of `deploy/argocd/values.yaml`. No token is mounted, and no pod runs as one.
- **Each AppProject but `default` names its account,** for the cluster's own API and every namespace. Its destinations still decide where it may deploy. `default` names none, so an Application in it can't sync.
- **Each account's role** has the verbs a sync uses (get, list, watch, create, update, patch, delete) on exactly the kinds that project's renders hold, Helm hooks included. `make deploy` renders each add-on's chart as Argo CD does on a running cluster: with its `crds/` folder, and with every add-on's CRDs served, so a template that checks for one renders (the load balancer controller's IngressClassParams does). Its rules name kinds, not namespaces, so it's a ClusterRole with a ClusterRoleBinding. `root`'s is a Role in `argocd`, where all its Applications go.
- **bind and escalate by name:** `karpenter`, `keda` and `logging` may escalate exactly the roles their renders make, and bind exactly the roles their bindings refer to. `platform` may bind and escalate any role: its add-ons (the Prometheus stack, Kyverno, the load balancer controller, CloudNativePG, External Secrets) make dozens of roles, which change with each chart version. No other project may bind or escalate at all.
- **Impersonation on,** in `argocd-cm`, in the same Helm release as the accounts and their roles.
- **The fence** matches the controller and the two preview projects' accounts.
- **`make deploy` holds it** (`deploy/test/sync-accounts.sh`): the flag, one account per project and nothing else of that name, and each role's kinds and names equal to what that project's renders hold. Any wildcard, unnamed bind or escalate outside `platform`, or a token mounted fails it. The fence's exact list is checked too.
- **Delivery:** the flag, the accounts and their roles are Argo CD's own values, installed by each bootstrap together (`make kind-up`, `plat env up`, or an apply of `infra/live/prod/gitops`). The projects' accounts and the fence come by GitOps. While the flag is off, Argo CD ignores the accounts the projects name, and the fence's new names match nothing.

## Alternatives considered

| Option | Why not |
|---|---|
| One sync account for every project, narrower than the controller | Every project could still write every other's kinds, the add-ons' RBAC included |
| A Role per destination namespace | Most add-ons write cluster-scoped objects (CRDs, webhooks, ClusterRoles), and a list per namespace and project multiplies the rules |
| bind and escalate on any role, for every project | Any project could make a role with any rights and bind it |
| `platform`'s roles listed by name too | Dozens of names that change with each chart version. A name allows any rules in that role (see Consequences), so the list would add churn and little safety |
| The accounts and the flag as an add-on synced from git | Argo CD's namespace stays the bootstrap's (ADR 0160), and the accounts must exist before the first sync that uses them |
| The flag alone by GitOps, the accounts at bootstrap | A sync with the flag on and an account missing fails: the two belong in one release |

## Consequences

- **Good:**
  - The API server enforces each project's kinds, not only Argo CD. An Application that points at the wrong project, or a project's check that has a hole, can't write what that project's account can't.
  - The audit log and a Forbidden error name the project that wrote, or tried to.
- **Bad / risks:**
  - **A kind missing from a role fails that project's syncs** with `Forbidden … system:serviceaccount:argocd:argocd-sync-<project>`. Other projects keep syncing, `root` included, so a fix in git still goes out. `make deploy` derives the kinds from renders made the way Argo CD makes them. A template that reads the live cluster (Helm's `lookup`) can still render differently there. The stopgap is one setting: `kubectl -n argocd patch configmap argocd-cm --type merge -p '{"data":{"application.sync.impersonation.enabled":"false"}}'` (rule 2: a human runs it). The controller's own account syncs again at the next retry, and the next bootstrap turns impersonation back on.
  - **escalate on a role, by name, allows any rules in it,** and bind on it lets the account grant it. An account that manages a controller's RBAC can therefore reach anything that controller's role could be widened to, and `platform`'s comes close to cluster-admin. Impersonation limits mistakes and misdirected Applications, not a change that review let into git.
  - **Karpenter runs only on prod:** its account's rules are first used at the next `plat env up`. They come from prod's own Applications and Karpenter's render, like the others.
  - **The controller keeps `*` on `*`:** it reads every kind for its cache, and impersonates. Narrowing it to reads and `impersonate` on these accounts is a follow-up.
  - **A chart upgrade that adds a kind or a role** needs this file changed in the same PR. `make deploy` names what's missing.
- **Follow-ups:** narrow the controller's own role (#78).

## How we'll know it was right

- At the next `make kind-up` and `plat env up`, every Application is Synced and Healthy with impersonation on.
- `kubectl auth can-i create clusterrolebindings --as=system:serviceaccount:argocd:argocd-sync-rarebit` answers `no`; the same for `argocd-sync-platform` answers `yes`.
- A sync's error, when one fails, names `argocd-sync-<project>`, not the controller.
