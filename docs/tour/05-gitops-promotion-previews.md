# GitOps, promotion and previews

How a change gets from a pull request to the server.

![Delivery: from a pull request to the server](../diagrams/delivery.svg)

## What it is

- **GitOps:** each cluster (the server, a local kind cluster, and EKS when it's up) runs its own Argo CD, which deploys from git. A root Application creates the projects and the ApplicationSets: the add-ons, the services and the previews ([`deploy/argocd/`](../../deploy/argocd/)).
- **One chart:** every service deploys with [`deploy/charts/service`](../../deploy/charts/service/). Values are layered: the service, then the environment, then the image tag.
- **What git can't hold** (the branch to follow, the registry) is on the cluster's Argo CD Secret, written by the bootstrap.
- **Promotion:** after a main build, a GitHub App opens a pull request that pins the new images by digest. It merges itself when `ci-ok` passes.
- **Previews:** a pull request that changes what a preview runs gets its own namespace, host, Postgres and Redis. Today they run on kind.

## Why

| Choice | Reason | ADR |
|---|---|---|
| App-of-apps with ApplicationSets | a new add-on or service is a file or a folder | [0051](../adr/0051-argo-cd-deploys-each-environment-from-git.md) |
| One chart for every service | the golden path's rules live in one place | [0045](../adr/0045-one-helm-chart-for-every-service.md) |
| Workloads stay when an Application goes | one lost label can't delete every service | [0058](../adr/0058-services-keep-their-workloads-when-their-application-goes.md) |
| A retry takes the latest commit | a revert isn't held back by the commit it fixes | [0060](../adr/0060-retried-syncs-take-the-latest-commit.md) |
| Promotion by pull request | every deploy is a checked, revertible commit | [0084](../adr/0084-promotion-pull-requests-from-a-github-app.md) |
| Preview guardrails from the cluster's branch | a pull request can't change its own limits | [0081](../adr/0081-a-preview-per-pull-request.md) |
| CI publishes preview state after the push | a preview never points at an image that isn't there | [0082](../adr/0082-preview-state-from-ci-by-digest.md) |
| A hostname per preview | previews share no browser storage or origin | [0080](../adr/0080-a-hostname-per-preview.md) |
| A native admission fence | a pull request's chart can't reach outside its preview | [0086](../adr/0086-a-native-admission-fence-for-previews.md) |
| A chart's generated certificate is made once | a new render can't split a webhook's CA from its key | [0124](../adr/0124-argo-cd-keeps-the-certificate-a-chart-makes-at-render-time.md) |
| Each project syncs as its own account | the API server, not only Argo CD, keeps each project to its kinds | [0156](../adr/0156-each-argo-cd-project-syncs-as-its-own-account.md) |
| Argo CD's own network policies, both ways | no pod in the cluster reaches its UI; its pods reach only DNS, the API and public HTTPS | [0160](../adr/0160-argo-cd-reached-only-by-port-forward.md) |

## From pull request to the server

```mermaid
flowchart TD
  pr["Pull request"] --> build["CI builds, scans and pushes the images to GHCR"]
  build --> state["CI writes the preview's commit and digests on the previews branch"]
  state --> preview["Argo CD creates namespace pr-N: guardrails and services"]
  preview --> comment["A comment on the pull request gives the address"]
  comment --> merge["A person merges"]
  merge --> gone["The preview and its namespace are deleted"]
  merge --> main["The main build pushes main-SHA images"]
  main --> promo["The promoter App opens a pull request: image-tags.yaml by digest"]
  promo -->|ci-ok passes| auto["It merges itself"]
  auto --> deploy["Argo CD on the server rolls it out; prod on AWS does too, while it's up"]
```

The promotion pull request may change only `image-tags.yaml` files. `ci-ok` runs the base branch's copy of [`ci/promotion-guard.sh`](../../ci/promotion-guard.sh), so the branch can't rewrite its own check. A promotion never moves an environment back to an older build. The same App opens one other pull request, the words players voted in: from its branch the guard admits new words in the category files and nothing else, and a person merges it ([ADR 0195](../adr/0195-words-players-voted-in-are-proposed-for-the-lists.md)).

## How it fails

| Failure | What happens | Runbook |
|---|---|---|
| No preview comment within 10 minutes | CI didn't publish, the cluster takes no previews, or the sync failed | [previews: diagnose](../runbooks/previews.md#diagnose-first-5-minutes) |
| A closed pull request's preview remains | it was reopened, or a deletion is waiting on a finalizer | [previews: diagnose](../runbooks/previews.md#diagnose-first-5-minutes) |
| A push whose image fails to build | the preview keeps running the last commit that has images | [ADR 0082](../adr/0082-preview-state-from-ci-by-digest.md) |
| A promotion fails `ci-ok` | it stays open; the next build supersedes it | [previews: fix](../runbooks/previews.md#fix) |
| A bad release | revert its commit with a pull request; Argo CD rolls back | [previews: fix](../runbooks/previews.md#fix) |
| A sync uses up its retries | it stays failed until someone starts it again | [kind runbook](../runbooks/kind.md) |
| A service's folder is removed from git | its workloads keep running until someone deletes them | [ADR 0058](../adr/0058-services-keep-their-workloads-when-their-application-goes.md) |
| A sync needs a kind its project's account lacks | that project's Applications fail with `Forbidden`, naming `argocd-sync-<project>`; the others keep syncing | [eks: roll back or escalate](../runbooks/eks.md#roll-back-or-escalate) |
| Argo CD can't reach git, a chart repository or GitHub's API | syncs or preview comments fail with `i/o timeout`: a path its NetworkPolicies miss | [eks: roll back or escalate](../runbooks/eks.md#roll-back-or-escalate) |
| A new service's image package is still private | its pods wait in `ImagePullBackOff` until an owner makes it public once | [images: make a package public](../runbooks/images.md#make-a-package-public) |
| An add-on's webhook certificate split across two renders (2026-12-08) | the API server refuses the webhook; for the ALB controller, the game's pods never reach the ALB (503, the page stays on "connecting") | [eks: roll back or escalate](../runbooks/eks.md#roll-back-or-escalate) |

## Limits

- Previews run on kind only. The server takes none, and in AWS they wait for a domain, so GitHub-hosted runners can't reach them ([ADR 0080](../adr/0080-a-hostname-per-preview.md)).
- Argo CD's only login is its admin user, reached only by port-forward until SSO ([ADR 0160](../adr/0160-argo-cd-reached-only-by-port-forward.md)).

## Proof

- **A push to git is the next deploy** within about 90 seconds ([ADR 0051](../adr/0051-argo-cd-deploys-each-environment-from-git.md)).
- **A revert during a failing sync:** on kind, the same operation's second try took the revert, 43 seconds after its push ([ADR 0060](../adr/0060-retried-syncs-take-the-latest-commit.md)).
- **A lost cluster label:** on kind, every Application went and every pod kept running; with the label back they were Synced and Healthy within 10 seconds ([ADR 0058](../adr/0058-services-keep-their-workloads-when-their-application-goes.md)).
- **From nothing:** kind reached a synced platform in 8 minutes 7 seconds on 2026-11-29, with the image builds cached ([kind runbook](../runbooks/kind.md)).
