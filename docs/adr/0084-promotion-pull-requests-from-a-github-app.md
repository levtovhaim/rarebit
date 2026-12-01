# 0084. After each main build, a GitHub App opens a pull request that pins the new images by digest, and it merges itself when ci-ok passes

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- CI builds `main-<sha7>` images on main (ADR 0061); environments run what `deploy/envs/<env>/<service>/image-tags.yaml` pins, by digest (ADR 0036), and Argo CD deploys from git (ADR 0051). Something has to move a new build into those files.
- `main` takes changes only through pull requests, and `ci-ok` is required (ADR 0043).
- A pull request opened with GitHub Actions' own token starts no workflow, so `ci-ok` would never report and the pull request could never merge.
- The image-tags files have no code owner (`.github/CODEOWNERS`), so a promotion is meant to merge without a person.

## Decision

- **ci.yml's `promote` job**, after a main build that pushed images, runs `ci/promote.sh` with a token for **a GitHub App of its own, `rarebit-promoter`** (Contents and Pull requests: read and write, Metadata: read; this repository only):
  - it reads the digests the push jobs left, and for each environment that pins those services (the migrate Job's file included), writes `main-<sha7>@sha256:<digest>` on a branch `promote/main-<sha7>`, through the contents API (signed as the App's);
  - **never backwards:** a file whose pinned build isn't older than this one (GitHub's compare) is kept, so builds that finish out of order can't roll an environment back;
  - it starts from the newest open promotion pull request, which carries what hasn't merged yet, and closes that one as superseded, so at most one is open;
  - it opens the pull request and turns on **auto-merge** (squash). `ci-ok` runs on it like on any other: the deploy check renders every environment with the new pins, and checks that each file holds a main build by digest and nothing else.
- **The lane is narrow, checked three ways:**
  - `ci/promote.sh` itself, running main's code with the App's token, compares a branch with main and refuses to build on, or turn auto-merge on for, one that changes anything but `deploy/envs/<env>/<service>/image-tags.yaml` (`ci/promotion-guard.sh --stdin`). It finds promotions by their exact head (`<owner>:promote/main-<sha7>`, since a fork can name its branch the same) and by the App's own login.
  - **In `ci-ok` itself:** for a pull request from a `promote/` branch, or any the promoter App opened, the ci-ok job runs the **base commit's** copy of `ci/promotion-guard.sh` (`git show HEAD^1:…`), from `ci.yml`, before it decides. Every changed file must be an image-tags file that still exists and holds `image.tag` alone, a main build by digest (`main-<sha7>@sha256:<digest>`). The repository comes from `deploy/apps`, so it's always a main image. The App can write any file but a workflow, so a branch that also rewrote `ci/` (the guard, `ci-ok.sh`) still fails here.
  - **A repository ruleset on `refs/heads/promote/**` lets only the promoter App create, update or delete those branches** (a repository setting, like the environment's). With it, nobody else can push onto a promotion whose auto-merge is on.
- **The App's key is in the GitHub environment `promotion`**, whose deployment rule admits main only: a pull request's workflow can't get it. One promotion at a time (`concurrency`).
- **Argo CD then rolls the environment out from git,** as it does any change.

## Alternatives considered

| Option | Why not |
|---|---|
| CI commits the pins to main directly | The ruleset requires a pull request; bypassing it for CI weakens it for everyone |
| Argo CD Image Updater | Watches registries and writes git itself: another controller with registry and git credentials, and promotion logic outside CI |
| A personal access token | A person's identity and every repository they can reach |
| `GITHUB_TOKEN` with "Allow GitHub Actions to create pull requests" | Starts no workflow: `ci-ok` never runs, and the pull request never merges |
| The merge queue | Not on yet; auto-merge with a required `ci-ok` gives the same "merge when green" for one pull request at a time |

## Consequences

- **Good:**
  - every deploy to an environment is a reviewed-by-CI, revertible commit in git;
  - nobody waits on a promotion, and a broken render stops it before it merges.
- **Bad / risks:**
  - **The App's key can write code** (Contents: write). Its blast radius: branches and pull requests in this repository; `main` only through a pull request that passes `ci-ok`, and auto-merge only for the promotion lane, which the guard keeps to image tags.
  - **GitHub makes an environment a job names when it doesn't exist,** unprotected: the `promotion` environment must exist with its branch rule before this merges, and the ruleset on `promote/**` before the first promotion.
  - A promotion that fails `ci-ok` stays open until the next build supersedes it.
- **Follow-ups:** an environment that should lag behind (a staging, a manual gate) would need a promotion without auto-merge.

## How we'll know it was right

- Every main build that changes a service opens one promotion pull request, which merges by itself within minutes, and Argo CD reports the new image in the environment.
- No promotion pull request ever changes anything but image tags.
