# Runbook: Redis's image from ECR Public, and the retired ECR repositories

- **Alert(s):** none of its own; a Redis pod that can't pull its image leaves the game's pods unready (`GameNotReady`)
- **Service:** ECR Public for Redis (ADR 0153), and the unused repositories from `infra/live/_global/ecr`
- **Severity:** page when a running environment's Redis can't start
- **Last fired on purpose:** 2026-11-26, the repositories' destroy guard: `terragrunt run -- destroy`, the `destroy` shortcut and `run --all -- destroy` all left the `_global` units alone, and `make infra` fails when the guard is removed. A failed pull hasn't been exercised.

**Our own images aren't in ECR since ADR 0185:** they are packages on GitHub's container registry ([images.md](images.md)).

## Redis's image from ECR Public

Both Redis pods, the game's (`deploy/apps/redis`) and Argo CD's cache, pull the Docker Official Image from its mirror on ECR Public, `public.ecr.aws/docker/library/redis`, pinned by digest, without logging in (ADR 0153). The node pulls it only when a Redis pod starts: an up, a replaced node, a rollout.

1. Read the pull error (Diagnose). `429` or `toomanyrequests` is ECR Public's limit for anonymous pulls (1 pull a second per Region, 500 GB a month): wait and the kubelet retries. `not found` or `manifest unknown` means the mirror no longer has that digest.
2. Check that both registries serve the pinned digest (read-only, no login; `D` is the pin's `sha256:…`):

   ```bash
   docker buildx imagetools inspect "public.ecr.aws/docker/library/redis@$D" | head -3
   docker buildx imagetools inspect "docker.io/library/redis@$D" | head -3
   ```

3. If ECR Public stays down or lost the digest and Docker Hub has it: revert the pull request that moved Redis to ECR Public (`git revert` of its commit, through a pull request). It changes the image's registry back in `deploy/apps/redis/values.yaml` and `deploy/argocd/values.yaml` and allows Docker Hub again in the chart and both image policies, in one change; the digest stays the same. Argo CD's own values take effect at the next up (`infra/live/prod/gitops` installs Argo CD).
4. A new Redis version: pin its digest from ECR Public, and check Docker Hub serves the same one (step 2).

Redis loads none of the image's bundled modules: an empty, read-only volume covers `/usr/local/lib/redis/modules`. Its log at start has no `Module '…' loaded` line, and `MODULE LIST` shows only `vectorset`, which Redis builds in. A command such as `FT.SEARCH` or `JSON.GET` is unknown there, on purpose.

## The retired repositories

`rarebit/<service>` and `rarebit/pr/<service>` held our images until ADR 0185. Nothing pushes to them or pulls from them. They bill for what they store until a person empties them.

Read what they hold (`R` is a repository, `rarebit/game` say):

```bash
aws ecr describe-images --profile rarebit --repository-name "$R" \
  --query 'reverse(sort_by(imageDetails,&imagePushedAt))[].[imageTags[0],imagePushedAt,imageDigest]' --output table   # newest first
```

Deletion is guarded three ways: `prevent_destroy` in the module, `force_delete = false`, and Terragrunt's destroy guard for `_global` (ADR 0037). So:

1. The images go first. **State-changing:** a human runs `aws ecr batch-delete-image` (CLAUDE.md → Rules, rule 2). An empty repository costs nothing.
2. The repositories themselves go only with a reviewed pull request that removes them from `ecr_repositories` in `infra/live/_global/shared.hcl`, plans both `_global/ecr` and `_global/github-oidc`, and lifts `prevent_destroy` for that one apply, which a human runs.

Don't empty them while an environment still pins an image that is only there: `bash deploy/check-images.sh prod` must pass first.

## Verify

- `describe-images` returns no image for an emptied repository.
- The Redis pod is `Running` with the pinned digest: `kubectl -n <namespace> get pod <pod> -o jsonpath='{.status.containerStatuses[0].imageID}'`.
