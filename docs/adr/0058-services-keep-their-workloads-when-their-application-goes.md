# 0058. The services ApplicationSet keeps a service's workloads when its Application goes, as the platform set does

- **Status:** accepted; supersedes ADR 0051 in part ("prune: what leaves git leaves the cluster", for a whole service)
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Each service is an Application that the `services` ApplicationSet generates** (ADR 0051), one per folder in `deploy/apps/`, for each cluster labeled `rarebit/env`, at the branch on the cluster's Secret.
- **Argo CD's ApplicationSet controller puts a finalizer on every Application it generates** (`resources-finalizer.argocd.argoproj.io`), unless the set says `preserveResourcesOnDeletion`. With that finalizer, deleting the Application deletes everything it deployed.
- **The set stops generating a service's Application, and deletes it, when:**
  - the cluster's Secret loses its `rarebit/env` label;
  - the branch on the Secret has no folder for the service;
  - the set itself is renamed, or removed from git (the root prunes it).
- **The `platform` set already kept what its Applications deployed; `services` didn't.**
- **On kind, 2026-11-30, with the label removed for 60 s:** every service's Deployment was deleted, Redis and every room in it included, and came back as new objects when the label did.
- **In an environment behind the ALB (#78), the same cascade also deletes both Ingresses.** The AWS Load Balancer Controller then deletes the IngressGroup's ALB, and a new one comes back with a new hostname. The game's allowed origin still names the old one, so it refuses every WebSocket until the origin step runs again.

## Decision

**The `services` ApplicationSet sets `spec.syncPolicy.preserveResourcesOnDeletion: true`**, as `platform` does:
- an Application the set stops generating takes only itself. Its workloads keep running, no longer managed, until the set generates the Application again, which adopts them;
- pruning inside an Application doesn't change: an object that leaves a service's render is removed;
- **so removing a service from git no longer takes it offline.** Removing one is a deliberate step: delete its folder, then the objects it deployed (`docs/runbooks/kind.md`). To take one offline in a hurry, turn its Ingress off in its values first (`ingress.enabled: false`), which its Application prunes;
- **the `rarebit` project warns about orphaned resources** (`orphanedResources.warn`). An object of a kind the project deploys, left in the namespace without an Application, shows as `OrphanedResourceWarning` on the project's Applications until it's deleted. Other kinds, such as the Secrets the bootstrap writes, aren't reported.

The render test checks the setting on every ApplicationSet (ADR 0045).

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the cascade, so that removing a service's folder removes the service | One lost label, wrong branch or renamed set deletes every service at once, with no review of the deletion itself |
| `applicationsSync: create-update`: the set never deletes an Application | A removed service's Application stays, failing on a path that no longer exists; a cluster that lost its label keeps Applications the set no longer selects |
| `Prune=false,Delete=false` on each ApplicationSet object in the root | Guards the set object only, not the label or branch cases; with this setting on both sets, a set removed from git takes only its Applications |
| `Delete=false` on every object the chart renders | Argo CD could then never remove anything of a service, including on purpose |

## Consequences

- **Good:**
  - no single field (a label, a branch, a set's name) can delete every service at once;
  - the add-ons and the services follow one rule.
- **Bad / risks:**
  - **a service removed from git keeps running and serving,** its Ingress included, until someone deletes its objects (the runbook). The orphan warning shows it, but nothing removes it;
  - **while its Application is gone, nothing self-heals the service:** a change made by hand stays until the Application comes back;
  - **on EKS, deleting the Applications no longer releases what costs money:** the Ingresses keep the ALB, and the pods keep their nodes. A teardown must delete the services' objects itself, and wait for the ALB to go.
- **Follow-ups:**
  - when prod moves to Argo CD (#78): the teardown deletes the services' objects by label and waits for the ALB, and the prod runbook gets the removal step.

## How we'll know it was right

- **On kind, 2026-11-30, the same 60 s without the label:** every Application went, and every pod kept running. With the label back, the Applications returned Synced and Healthy within 10 s, over the same Deployments (the same UIDs).
- **Applications generated before the change lost their finalizer** on the set's first reconcile with it.
- **An orphaned Service planted on kind** showed as `OrphanedResourceWarning: Application has 1 orphaned resources` within 5 s.
- A service removed on purpose leaves nothing behind once the runbook's step is done.
