# Runbook: our images on GitHub's container registry

- **Alert(s):** none; it shows as a failed `image` job in CI, `deploy/check-images.sh` naming an image, or a pod in `ImagePullBackOff`
- **Service:** the packages `ghcr.io/levtovhaim/rarebit/<service>` (ADR 0185)
- **Severity:** page when a running environment can't start a pod, ticket for a failed push
- **Last fired on purpose:** never on the real registry. `ci/test-push-image.sh` and `ci/test-check-images.sh` (in `make check`) run every case below against a fake one.

Each service has one package. `main-<sha7>` is a build of main, `pr-<number>-<sha7>` a pull request's. CI pushes both, and environments pull by digest, without a login. Redis comes from ECR Public instead ([ecr.md](ecr.md#rediss-image-from-ecr-public)).

## What it means

| Message | What's wrong |
|---|---|
| CI warns `A private package`, `check-images` says `gives no access without a login`, or a pod's pull fails with `401`, `403` or `denied` | The package is private, as every new one is, or it doesn't exist: [make it public](#make-a-package-public) |
| `check-images` says `isn't there (HTTP 404)`, or a pod's pull fails with `not found` or `manifest unknown` | That digest was deleted, or was never pushed: [a missing image](#an-image-that-is-missing) |
| CI: `exists with other content` | The tag holds another image than this build. A second build of one commit makes different bytes: push a new commit. If nobody built it twice, see [a tag that moved](#a-tag-that-moved) |
| `promote` fails: `main-<sha7> is … in the registry, not …` | The digest a push job handed on isn't what main's tag names: something replaced the run's artifact, or moved the tag. Treat it as [a tag that moved](#a-tag-that-moved) before you re-run anything |
| CI: the registry `answered` something else (`401`, `403`, `429`, `5xx`) | GHCR refused or failed. Check [githubstatus.com](https://www.githubstatus.com), then re-run the failed jobs. On `403`, check that the package's settings still list this repository under **Manage Actions access** |
| A pod's pull fails with `no match for platform in manifest` | The image is amd64 and the node isn't |

## Impact on players

None while pods keep running. It matters when a pod has to start: a rollout, a restart on a new node, a new environment.

## Diagnose (first 5 minutes)

All read-only, and no login needed:

```bash
bash deploy/check-images.sh ovh                                         # every image the server pins; prod: AWS's
docker buildx imagetools inspect ghcr.io/levtovhaim/rarebit/game@sha256:<digest>
kubectl -n <namespace> describe pod <pod> | grep -A3 -E 'Failed|Back-off'   # the pull error, word for word
```

The versions of a package, with who pushed them and when: `https://github.com/levtovhaim/rarebit/pkgs/container/rarebit%2F<service>`.

## Fix

### Make a package public

Once per service, after CI's first push of it. An owner of the organization does it on github.com. **A public package can't be made private again.**

1. Open `https://github.com/orgs/levtovhaim/packages`, and click `rarebit/<service>`.
2. **Package settings**, on the right.
3. At the bottom, in **Danger Zone**: **Change visibility**.
4. Choose **Public**, type the package's name (`rarebit/<service>`), and confirm.
5. On the same page, under **Manage Actions access**, change this repository's role from **Admin** to **Write**. CI can still push, and no workflow can delete an image an environment runs.

If **Public** can't be chosen, allow it first: the organization's **Settings → Packages → Package creation → Public**.

Then check: `docker buildx imagetools inspect ghcr.io/levtovhaim/rarebit/<service>:<tag>` answers on a machine that isn't logged in. Pods that were waiting pull it by themselves within about 5 minutes.

### An image that is missing

1. **For an environment:** pin a build that is there. Merge the open promotion pull request, or have CI build and promote every image from main's newest commit: `gh workflow run ci.yml --ref main`. **State-changing:** it pushes images and opens a promotion. It fails for an image that commit pushed already, since a second build has other bytes: the next merge that changes the image makes a new one.
2. **For a preview:** push a commit to the pull request.
3. **Deleted by mistake:** an owner can restore a version for 30 days, in **Package settings → Deleted versions**.

### A tag that moved

What runs doesn't change: every pin is a digest. Find out who moved it, though. The package's page shows each version and when it was pushed. A `main-` tag should only ever come from ci.yml's run on main, whose summary names the digest it pushed. If another job pushed it, treat that as an incident: only `_build-service.yml` may have `packages: write`.

### Push by hand, when CI can't

Break-glass, run by a person, since it publishes images:

```bash
gh auth refresh --scopes write:packages          # the right to push, which gh's usual login doesn't have
bash deploy/push-images.sh ovh                   # builds origin/main in a clean checkout, pushes, writes the server's pins
gh auth refresh --remove-scopes write:packages
```

Then commit the `image-tags.yaml` files on a branch and open a pull request. The script never pushes over a tag that exists.

## Verify

- `bash deploy/check-images.sh ovh` (and `prod`, for AWS) lists every service and exits 0.
- The pod is `Running` with the pinned digest: `kubectl -n <namespace> get pod <pod> -o jsonpath='{.status.containerStatuses[0].imageID}'`.

## Roll back or escalate

- Roll an environment back with a pull request that reverts its promotion (docs/runbooks/previews.md). Older images are still there: nothing expires.
- GHCR down with a pod waiting: nothing to do but wait for it. Don't restart the pods that run.

## Prevention

- CI refuses to push over a tag, reads back what it pushed, and hands on that digest only (`ci/test-push-image.sh`).
- `ci/test-changed-checks.sh` fails when another job asks for `packages: write`.
- `env.sh up` runs `deploy/check-images.sh` before anything bills.
