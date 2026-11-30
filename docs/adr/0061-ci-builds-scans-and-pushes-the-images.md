# 0061. CI builds, scans and pushes each changed service's image, taking its AWS role through OIDC with no third-party action

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Images were pushed by hand** (`deploy/push-images.sh`, ADR 0040's break-glass), so prod ran whatever someone built last, and no pull request had an image a preview could run.
- **The registries and roles exist** (ADRs 0036, 0038, 0040): a main and a PR repository per service; `gha-ci-pr` may push only to `rarebit/pr/*` and is trusted for `pull_request` tokens; `gha-ci-main` may push to the main repositories and is trusted only for main's tokens.
- **ECR tags are immutable,** and ECR keeps the newest 50 `main-` images per service (ADR 0036): every main build uses up one of the 50.

## Decision

**`.github/workflows/_build-service.yml` builds one service's image; `ci.yml` runs it for each changed service.**
- **Which services:** on a pull request, the ones whose checks the change picked (validator, game, web, bots); on main, only what the merged commit changed (`HEAD^1`), so a docs merge builds nothing; the merge queue and manual runs, what their checks cover.
- **Two jobs, so nothing a build runs can reach AWS:** `build` (no OIDC token) builds, checks and scans the image, and hands it to `push` as an artifact; `push` takes the role and runs only the AWS CLI and Docker.
- **Build:** `make <service>-image` from the pull request's head commit (the commit its tag names, which a preview runs), or main's commit. The image's `org.opencontainers.image.revision` label must equal that commit's short SHA, which the Makefile stamps and `/version` reports.
- **Scan:** Trivy fails the build on any HIGH or CRITICAL vulnerability that has a fix, and on any secret in the image's layers (which gitleaks never sees).
- **Push:**
  - a pull request from this repository: `gha-ci-pr`, `rarebit/pr/<service>:pr-<number>-<sha7>`;
  - main: `gha-ci-main`, `rarebit/<service>:main-<sha7>`;
  - the merge queue and a fork's pull request: build and scan only. GitHub gives them no token any role trusts.
- **A tag that exists already** must hold these exact bytes, the same config digest, as when a push job is re-run with its artifact: then the push is skipped. Anything else fails it, a matching label included (anyone who can push can set one). A tag is never trusted for existing; a new build of the same commit needs a new commit.
- **The role, with no third-party action:** `.github/actions/aws-role` reads the job's OIDC token with curl, prints its claims, and hands it to the AWS CLI as a web identity token file.
- **The ECR login** goes into a Docker config of the job's own, deleted at the end with the token.
- **The account ID** is the secret `RAREBIT_AWS_ACCOUNT_ID`, so logs mask it (ADR 0035); the summary names repository, tag and digest, never the registry's host.
- **`ci-ok`** waits for the images: they may skip only when the changes job listed none.
- **Only the image push and the plan may get an OIDC token:** `ci/test-changed-checks.sh` fails on any other job, in a `.yml` or `.yaml` workflow, with `id-token: write` or `write-all`.

## Alternatives considered

| Option | Why not |
|---|---|
| `aws-actions/configure-aws-credentials` | One more third-party action holding the token, for what a curl and two environment variables do |
| Build every image on every main push | A docs merge would use up one of each service's 50 kept main images, for an image identical to the last |
| Each image a check in `checks.yaml` | On main every check counts as picked, so every image would build on every merge |
| One job that builds and pushes | Every tool the build runs (make, Trivy, mise's downloads) could mint the job's token and take the role |
| `docker buildx --push` with provenance | It pushes an index and attestations that the untagged-image rule would have to be tested against (#62); a plain image is what deploys today |

## Consequences

- **Good:**
  - every pull request gets scanned images that a preview can run, and main gets the images a promotion pins;
  - no stored AWS key anywhere;
  - the pull request role can't write a main image, even from a malicious pull request (ADR 0040).
- **Bad / risks:**
  - **a pull request's author controls both jobs,** and with them the PR role: it can push to `rarebit/pr/*`, which a preview runs, and nothing else. A Renovate pull request is such an author too (ADR 0063);
  - **the artifact** adds the image's size to each run's storage for a day;
  - **until IAM pins `gha-ci-main` to this workflow** (`job_workflow_ref`, #62), the OIDC allowlist test is what keeps other workflows on main from asking for a token;
  - **no build cache** (ADR 0044): each image builds from scratch, a few minutes each.
- **Follow-ups:** the `job_workflow_ref` condition, deleting a closed pull request's images, and the untagged-image test (#62).

## How we'll know it was right

- A pull request that changes one service builds and pushes only that service's image, and `gh secret list` shows no AWS key.
- Main images appear as `main-<sha7>` after each merge that changed their service.
