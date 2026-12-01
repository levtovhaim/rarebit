# 0083. Argo CD comments each preview's address and state on its pull request, as a GitHub App that may only read pull requests and write comments

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- A preview is useful when its author sees it's up and where: a comment on the pull request once it's healthy (#80).
- Only the cluster knows when a preview is healthy. GitHub-hosted CI can't reach kind, and shouldn't wait on a deploy.
- Argo CD's pull request generator calls GitHub's API on every reconcile. Without credentials it shares 60 requests an hour per address with everything else on the machine.
- A credential in the cluster sits on a laptop for kind, and in a cluster that runs pull requests' code.

## Decision

- **Argo CD Notifications** (in its chart, `deploy/argocd/values.yaml`) comment on the preview's pull request, through its GitHub service as a GitHub App:
  - `on-preview-ready`, once per commit, when the sync succeeded and everything is healthy (the migrate Job done, every service ready): the address and the commit;
  - `on-preview-failed`, once per commit, when the sync fails or a service degrades;
  - one comment, updated in place (`commentTag: preview`), found by the commit the preview runs (`rarebit/sha`, ADR 0082).
- **A GitHub App of its own, `rarebit-previews`**, installed on this repository only, with **Pull requests: read and write** and Metadata: read, nothing else. It can't push, merge or touch a workflow. Pull requests: write does let it submit a review, an approval included, so it must never count as a reviewer once reviews are required. The same key serves the pull request generator (`appSecretName`) at an App's rate limit.
- **Its key comes from the cluster's bootstrap,** never git: on kind from a file outside the repository (`RAREBIT_PREVIEWS_APP_KEY_FILE`, `.mise.local.toml`), in two Secrets in `argocd`, applied server-side so no copy lands in an annotation. Without it, the cluster takes no previews.

## Alternatives considered

| Option | Why not |
|---|---|
| CI comments the address after the push | It can't tell whether the preview came up, and can't reach kind to check |
| A personal access token | A person's identity and all their repositories; no per-permission scope |
| The promoter App (ADR 0084) for this too | Its key can write code; this one sits in a cluster that runs untrusted code |
| A commit status instead of a comment | Hidden among the checks; a link is what the author needs |

## Consequences

- **Good:**
  - the author gets one comment, kept current, from the thing that knows the preview's state;
  - a leaked key can read pull requests, comment and submit reviews, nothing more; no approval is required today, and once one is, this App must not be among the reviewers that count.
- **Bad / risks:**
  - Argo CD's notifications controller runs in every cluster; prod's has no key and only logs that it can't comment.
  - The comment shows the preview's address; on kind that's `localhost`, useful only on the machine running kind.
  - **A stacked pull request gets its base's comment first.** The commit is found by GitHub's list of pull requests containing it, and a pull request branched from another one contains the other's head. Seen on kind: #158, branched from #107's branch, got "#107's preview ready" a minute after its push; its own replaced it (same tag) three minutes later. The comment names its own pull request, so the stray one is clearly not the stacked pull request's.
- **Follow-ups:** the key from SSM through External Secrets when AWS takes previews (ADR 0080).

## How we'll know it was right

- Each preview's pull request has one comment, updated with each push that deploys.
- The App's permissions page lists Pull requests and Metadata only.
