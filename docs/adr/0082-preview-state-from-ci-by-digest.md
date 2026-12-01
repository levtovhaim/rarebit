# 0082. CI publishes what each preview runs, its commit and its images by digest, on a previews branch, once the images are pushed

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- Argo CD's pull request generator knows a pull request's head commit the moment it's pushed, but not its images: CI builds and pushes them minutes later (ADR 0061), and only CI knows their digests.
- Every image runs by digest (CLAUDE.md rule 4): the shared chart's schema refuses a tag alone (ADR 0045).
- Deploying `pr-<n>-<sha7>` from the generator's head commit would roll each new push to images that don't exist yet: pods in `ImagePullBackOff` for minutes, with the kubelet's back-off growing to 5 minutes.
- The plan was for CI to add the `preview` label after the push. That fixes the first deploy only, not later pushes.

## Decision

- **CI writes `pr-<n>.yaml` onto a `previews` branch** (`ci/preview-state.sh`, from ci.yml's `preview` job) once the pull request's three images are pushed: the commit they were built from and each image as `pr-<n>-<sha7>@sha256:<digest>`. The branch has no history of main's and holds only these files. CI makes it the first time.
- **The previews ApplicationSets read it** with a git files generator, in a matrix with the pull request generator (ADR 0081): no file, no preview. The services Application renders the chart and values at the file's commit, with the file's digests. So a preview always runs one commit's chart with that commit's images, and a new push changes it only once its images are in.
- **Every value from the file is checked before use** in the template: the commit is 40 hex digits, each image is this pull request's, from this commit, by digest. A value that fails becomes one that fails that preview's sync only (an invalid commit or tag), never the whole set.
- **The first time only, CI labels the pull request `preview`** after writing the file. Later pushes leave the label alone, so a person who removed it, ending the preview, isn't overruled.
- **The job runs in class `gate`** (GitHub-hosted only) with its own `GITHUB_TOKEN`: contents and pull requests, write, this repository only. Its writes start no workflow (GitHub's rule for that token), and only ci.yml runs on push, for main.

## Alternatives considered

| Option | Why not |
|---|---|
| Image tags from the generator's head commit, the schema relaxed for PR images | No digest, and every push rolls to images that aren't pushed yet |
| CI commits the digests to the pull request's own branch | Rewrites the author's branch on every push |
| Argo CD Image Updater | Another controller with registry credentials and git write access, for what CI already knows |
| An ApplicationSet plugin generator asking ECR | A service to write and run, with AWS credentials in the cluster |
| Remove and re-add the label on each push | Deletes the preview, its database included, on every push |

## Consequences

- **Good:**
  - previews keep the platform's rule: nothing runs by tag alone;
  - a preview never points at an image that isn't pushed; while a push builds, the preview keeps running the last one.
- **Bad / risks:**
  - **A branch CI writes to, which drives deployments.** Anyone with push access can write a file there, as they can push code, and any same-repository pull request's `preview` job can rewrite another pull request's file: state writers are trusted at "write access". The template only ever runs images from `rarebit/pr/<service>` (pushed only by CI's pull request role, ADR 0040) in that pull request's own namespace, and the fence holds what runs there (ADR 0086).
  - A file that's no YAML at all, or a key that collides with the generator's, fails the whole set until fixed.
  - Closed pull requests' files stay until the janitor drops them (ADR 0081); they deploy nothing, since the pull request generator lists only open ones.
- **Follow-ups:** none.

## How we'll know it was right

- No preview pod in `ImagePullBackOff` after a push.
- The preview's `/version` names the commit in its file.
