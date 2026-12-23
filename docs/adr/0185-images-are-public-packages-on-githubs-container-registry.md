# 0185. Our images are public packages on GitHub's container registry, one per service

- **Status:** accepted; supersedes ADR 0036 (two ECR repositories per service, immutable tags, expiry rules), ADR 0040 (the repository policies on them) and ADR 0085 (kind's ECR mirror), and in part ADR 0061 (where CI pushes, and its AWS role), ADR 0084 (what makes a pinned image main's), ADR 0086 and ADR 0162 (the registry in the two image rules) and ADR 0102 (a new service's first pull request)
- **Date:** 2026-12-23
- **Deciders:** platform owner

## Context

- **The game moves to a server outside AWS,** and after the move the project's AWS account must cost nothing. Everything CI and the clusters need from AWS has to go, and the images are the largest part: every image build takes an AWS role to push, and every cluster pulls from ECR.
- **ECR pulls need an AWS login.** On EKS the node's role has one. A cluster anywhere else needs a token that lasts 12 hours, as kind's mirror did (ADR 0085), and something to renew it.
- **Nothing in the images is private.** They are built from this public repository, and Trivy fails a build whose layers hold a secret (ADR 0061).
- **GitHub's container registry (GHCR)** takes a push from a workflow with the job's own `GITHUB_TOKEN`. Public packages are [free](https://docs.github.com/en/billing/concepts/product-billing/github-packages), and anyone can pull them without a login. ADR 0036 had rejected it because a private package would need a pull token in every cluster. A public one doesn't.
- **Two things ECR did, GHCR doesn't:**
  - its tags can be moved: a push to an existing tag replaces what the tag names;
  - a workflow's right to push (`packages: write`) covers every package of the repository. There is no narrower grant for one package or one kind of tag.

## Decision

**CI pushes each service's image to one public package, `ghcr.io/levtovhaim/rarebit/<service>`, and every environment pulls it by digest, without a login.** kind still builds its own images into its local registry.

- **One package per service, for main's and pull requests' images.** The tag tells them apart: `main-<sha7>` and `pr-<number>-<sha7>`. A second package for pull requests would look like the old split without its protection, since the same token can write both.
- **CI pushes with the job's own token.** Only `_build-service.yml`'s `push` job, and the job in ci.yml that calls it, have `packages: write`. `ci/test-changed-checks.sh` fails when any other job asks for it. The image jobs take no AWS role and get no OIDC token.
- **What ADR 0061 guaranteed stays:** the build has no write access, Trivy scans before the push, the image goes over as an artifact whose sha256 is a job output, and the merge queue and forks build without pushing.
- **The push job makes up for tags that can move:**
  - it pushes only when the registry says the tag isn't there (`404`);
  - a tag that exists must hold this very image, compared by its config digest: then nothing is pushed, and that image's digest is handed on. Other content fails the job;
  - an index passes only when it holds one image, `linux/amd64`, beside attestations. With a second one, a cluster could run another image than the one compared;
  - any other answer from the registry fails the job too;
  - it reads the image back by digest and compares it before it hands the digest on;
  - it works out the tag itself, from the event. The build job runs the pull request's own files, so it doesn't get to choose.
- **The promotion checks each digest against main's tag in the registry** before it pins it. The digests travel as artifacts, which any job of a run can replace. Moving the tag as well takes `packages: write`.
- **What runs is always the digest.** The promotion and the preview state pin `<tag>@sha256:<digest>`, and Kubernetes pulls by the digest, whatever the tag names later.
- **The registry's name is no secret,** so it's written where it's used: `image_registry` in `infra/live/prod/gitops`, the shared chart's schema, and the two image rules.
  - The app namespace takes our images only as `ghcr.io/levtovhaim/rarebit/<service>:main-<sha7>@sha256:…`. The old rule took any AWS account's ECR.
  - A preview takes them only with its own number in the tag: `pr-<n>-<sha7>`.
- **An owner makes each package public, once.** GHCR creates a package as private, and only a person can change that, in its settings ([runbook](../runbooks/images.md)). Until then CI's push warns that no cluster can pull it.
- **`deploy/check-images.sh <env>`** checks, without a login, that every image an environment pins can be pulled. `env.sh up` runs it before anything bills.
- **A new service is one pull request.** `plat new-service` loses `--repositories-only`: the first push makes the package.

## Alternatives considered

| Option | Why not |
|---|---|
| Stay on ECR | Its storage bills, every cluster outside AWS needs a login that lasts 12 hours, and CI stops with the AWS account |
| Private packages on GHCR | Each cluster needs a stored token to pull, to hide images anyone can build from this repository |
| Separate packages for pull requests' images | The token can write both, so it protects nothing, and each package is one more to make public by hand |
| Docker Hub | Its anonymous pull limit per address is why ADR 0153 left it, and CI would need a stored token |
| A registry on the game's server | The server would need its own images to start, and one disk would hold the game and every image |
| Signed images, checked in the cluster (cosign with GitHub's OIDC) | It would prove that main's workflow built an image, which a tag can't. Worth doing, but it's a tool, a policy and a new way to fail, so it gets its own decision |

## Consequences

- **Good:**
  - CI, previews and every environment work with no AWS account;
  - no credential pulls an image anywhere, and none is stored to push one;
  - previews on kind start without an AWS login, a mirror, or a token that runs out;
  - a new service needs no Terraform apply.
- **Bad / risks:**
  - **a pull request can reach main's tags.** Its author controls its workflow file, so a branch of this repository can ask for `packages: write` and push over a `main-` tag, or delete a version if the repository is an admin of the package, as GitHub makes it by default. Forks can't: their token is read-only. Before, a repository policy refused that push. What's left:
    - an environment runs only digests that are merged into git, so moving a tag changes nothing that runs;
    - a promotion pins a digest only when main's push job handed it on and main's tag names it;
    - **a `main-` tag in front of a pull request's digest passes the promotion guard and the image rule.** Someone would still have to merge it, or the promoter App would have to write it. Signed images would close this;
    - a deleted version can't be pulled by a new pod. The runbook has the owner lower the repository's role on each package to Write, which stops workflows deleting. An owner can restore a version for 30 days;
  - **nothing expires.** Every push of a pull request leaves its images. They're free today, and GitHub promises a month's notice before it charges for the container registry's storage;
  - **a public package can't be made private again;**
  - **GitHub is now also the registry.** When it's down, a pod that must start on a node without the image waits. Running pods don't;
  - **a pull request opened before this change** renders a chart that refuses `ghcr.io`, so its preview fails until main is merged into it.
- **Follow-ups:**
  - remove the `gha-ci-pr` and `gha-ci-main` roles and empty the ECR repositories ([runbook](../runbooks/ecr.md));
  - delete old `pr-` images on a schedule;
  - sign images in main's workflow, and check the signature in the cluster.

## How we'll know it was right

- A pull request's `image` jobs push with no secret and no AWS role.
- `bash deploy/check-images.sh prod` passes with no login on the machine.
- No pod waits in `ImagePullBackOff` for one of our images because of a login or an expired image.
