# 0058. The services ApplicationSet keeps a service's workloads when its Application goes, as the platform set does

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

Supersedes, in [0051](0051-argo-cd-deploys-each-environment-from-git.md), that a service removed from git is removed from the cluster.

## Context

- **Each service is an Application that the `services` ApplicationSet generates** (ADR 0051), one per folder in `deploy/apps/`, for each cluster labeled `rarebit/env`, at the branch on the cluster's Secret.
- **Argo CD's ApplicationSet controller puts a finalizer on every Application it generates** (`resources-finalizer.argocd.argoproj.io`), unless the set says `preserveResourcesOnDeletion`. With that finalizer, deleting the Application deletes everything it deployed.
- **The set stops generating a service's Application, and deletes it, when:**
  - the cluster's Secret loses its `rarebit/env` label;
  - the branch on the Secret has no folder for the service;
  - the set itself is renamed, or removed from git (the root prunes it).
- **The `platform` set already keeps what its Applications deployed; `services` didn't.** ADR 0051's "a cluster losing its label deletes Applications but not the data under them" held for the add-ons only.
- **What a cascade would delete, in an environment behind the ALB (#78):**
  - both Ingresses. The AWS Load Balancer Controller then deletes the IngressGroup's ALB, and a new one comes back with a new hostname. The game's allowed origin still names the old one, so it refuses every WebSocket until the origin step runs again.
  - Redis, so every room in play is lost.
  - On kind, the same without the ALB.

## Decision

**The `services` ApplicationSet sets `spec.syncPolicy.preserveResourcesOnDeletion: true`**, as `platform` does:
- an Application the set stops generating takes only itself. Its workloads keep running, no longer managed, until the set generates the Application again, which adopts them;
- pruning inside an Application doesn't change: an object that leaves a service's render is removed;
- removing a whole service is a deliberate step: delete its folder in git, then the objects it deployed (`docs/runbooks/kind.md`).

**The render test checks the setting on every ApplicationSet** in `deploy/argocd/apps`, with kubeconform against Argo CD's own schemas, so a misspelled field fails too.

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
  - **a service removed from git keeps running,** no longer managed, until someone deletes its objects (the runbook);
  - **while its Application is gone, nothing self-heals the service:** a change made by hand stays until the Application comes back.

## How we'll know it was right

- On kind: with the cluster's label removed, the services' Applications go and their pods keep running; with the label back, the Applications return Synced, and the pods weren't restarted.
- A service removed on purpose leaves nothing behind once the runbook's step is done.
