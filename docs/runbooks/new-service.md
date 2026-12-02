# Runbook: a new service

- **Alert(s):** none (a procedure)
- **Service:** the platform: `plat new-service` (`platform/cli`, ADR 0102)
- **Severity:** none
- **Last fired on purpose:** not an alert

How a new service gets from `plat new-service` to prod, and what to look at when a step stops. The path is the same one every other change takes: checks, preview, merge, promotion, Argo CD.

## The path

1. **Make it**, in a checkout of main, on a new branch (in WSL, with mise's tools):

   ```bash
   git switch -c feat/<name> origin/main
   cd platform/cli && uv run plat new-service <name> \
     --description "One sentence: what it does." --owner <github-login> --tier <1|2|3>
   ```

   `--dry-run` lists what it would write. It writes:
   - the service in `apps/<name>/`: a Go HTTP service with the runtime contract, its Dockerfile, tests, image smoke test and make targets;
   - its chart values in `deploy/apps/<name>/` and `deploy/envs/{kind,prod,preview}/<name>/`;
   - `catalog/<name>.yaml` and `docs/runbooks/<name>.md`.

   It also adds the service to:
   - `ci/checks.yaml` and `.github/workflows/ci.yml`: its check, and ci-ok's `needs`;
   - the previews ApplicationSet;
   - `image_services` in `infra/live/_global/shared.hcl`.

   It refuses, and writes nothing, when the name is taken or one of those files isn't shaped as it expects.
2. **Check it:** `make <name> <name>-image-smoke`, then `make check`, `make deploy` and `make infra`.
3. **Describe it** in `docs/architecture.md` (CLAUDE.md → Documentation map), commit (`feat: …`), push, and open the pull request. Its plan comment shows `_global/ecr` adding two repositories and `_global/github-oidc` changing the CI roles' policies.
4. **The image repositories** (CLAUDE.md rule 2: a person runs it; empty repositories cost nothing, images about $0.10 per GB-month). From the pull request's branch, in WSL, after `aws login --profile rarebit`:

   ```bash
   cd infra/live/_global/ecr && terragrunt apply          # 2 to add: rarebit/<name>, rarebit/pr/<name>
   cd ../github-oidc && terragrunt apply                  # the CI roles may push to them
   ```

   Then re-run the pull request's failed jobs (`gh run rerun <run id> --failed`): the `image` job for `<name>` pushes, and the preview follows.
5. **The preview** runs `<name>` with the others (`pr-<number>`, docs/runbooks/previews.md).
6. **Merge.** Main's build pushes `rarebit/<name>:main-<sha7>`, and the promotion pull request writes `deploy/envs/prod/<name>/image-tags.yaml` for the first time. It merges itself when ci-ok passes (ADR 0084). Argo CD deploys it to prod on the next sync; kind gets it at the next `make kind-up`, which builds its image.

## Diagnose (first 5 minutes)

| Symptom | Cause and fix |
|---|---|
| `refused: … exists already` | The name is taken in `apps/`, `deploy/apps/`, `catalog/` or `docs/runbooks/`. Pick another. |
| `refused: … expected one … was it reformatted?` | One of the four files plat edits isn't where it expects (ci.yml's marker comment, the previews list, `image_services`, `checks:` as the last key). Put it back, or fix `platform/cli/src/plat/new_service.py` and its tests in the same pull request. |
| `make check` fails: `image <name>: a check of its name` or `shared.hcl's image_services` | A service with a Dockerfile but no check, or no ECR repositories: the case `plat new-service` covers. Add what's missing. |
| The `image` job fails at the push: `RepositoryNotFoundException`, or `no identity-based policy allows` | Step 4 isn't applied yet, or only `_global/ecr` is (docs/runbooks/ecr.md). |
| The `preview` job fails: `no digest for <name>` | Its `image` job failed. Fix that, then re-run the failed jobs. |
| Prod's Application `<name>` has a ComparisonError about `image.tag` | No pin yet: main's build of `<name>` failed, or its promotion hasn't merged. Read the `image` and `promote` jobs of main's run. |
| `plat env up` stops: `deploy/envs/prod/<name>/image-tags.yaml pins no main-<sha7>@sha256 image` | The same: up won't start a prod that can't run every service. Merge the promotion first. |
| kind's Application `<name>` has no image tag | kind deploys main's services but builds images only at `make kind-up`: run it again. |

## Roll back or escalate

To remove a service that shouldn't exist, one pull request removes its folders and its places in the four files. What that leaves behind:
- **Its Application goes, its workloads stay:** the services ApplicationSet keeps what an Application it stops generating deployed (ADR 0058). A person deletes them by label (CLAUDE.md rule 2): `kubectl -n rarebit delete deploy,svc,sa,pdb,servicemonitor -l app.kubernetes.io/name=<name>`.
- **Its ECR repositories stay:** `prevent_destroy` keeps them, so removing them is a person's deliberate change in `_global/ecr`.

## Prevention

`ci/test-changed-checks.sh` (in `make check`) fails a service with a Dockerfile that has no check or no image repositories, and `deploy/test/render.sh` fails one that previews don't run. `plat`'s tests run the command on a copy of the repository and run `ci/test-changed-checks.sh` on the result.
