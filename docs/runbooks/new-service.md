# Runbook: a new service

- **Alert(s):** none (a procedure)
- **Service:** the platform: `plat new-service` (`platform/cli`, ADR 0102)
- **Severity:** none
- **Last fired on purpose:** not an alert

How a new service gets from `plat new-service` to prod, and what to look at when a step stops. The path is the same one every other change takes: checks, preview, merge, promotion, Argo CD.

## The path

Two pull requests: the image repositories first, applied from main, then the service. Run `plat` in WSL, with mise's tools.

1. **The repositories:** on a branch from main,

   ```bash
   git switch -c infra/<name>-repositories origin/main
   cd platform/cli && uv run plat new-service <name> --repositories-only
   ```

   It adds the name to `image_services` in `infra/live/_global/shared.hcl`, and nothing else. It refuses, and writes nothing, when the name is taken: a service, a make target or variable, a CI check. Then `make check` and `make infra`, commit (`infra: …`), and open the pull request. Its plan comment shows:
   - `_global/ecr` adding `rarebit/<name>` and `rarebit/pr/<name>`;
   - `_global/github-oidc` letting the CI roles push to them.
2. **Apply them from main**, once that pull request merges. A person runs it (CLAUDE.md rule 2); empty repositories cost nothing, and images about $0.10 per GB-month. In WSL, after `aws login --profile rarebit`:

   ```bash
   git switch main && git pull
   cd infra/live/_global/ecr && terragrunt apply          # 2 to add: rarebit/<name>, rarebit/pr/<name>
   cd ../github-oidc && terragrunt apply                  # the CI roles' policies name them
   ```

   Never from an unmerged branch: `github-oidc` holds every CI role's trust and permission policies, so an apply from a branch would apply whatever that branch has there.
3. **The service:** on a new branch from main,

   ```bash
   git switch -c feat/<name> origin/main
   cd platform/cli && uv run plat new-service <name> \
     --description "One sentence: what it does." --owner <github-login> --tier <1|2|3>
   ```

   `--dry-run` lists what it would write. It refuses until step 1 is on the branch. It writes:
   - the service in `apps/<name>/`: a Go HTTP service with the runtime contract, its Dockerfile, tests and image smoke test;
   - its chart values in `deploy/apps/<name>/` and `deploy/envs/{kind,prod,preview}/<name>/`;
   - `catalog/<name>.yaml` and `docs/runbooks/<name>.md`.

   It also adds the service to:
   - `ci/checks.yaml` and `.github/workflows/ci.yml`: its check, and ci-ok's `needs`;
   - the root Makefile: `make <name>`, `make <name>-image` and `make <name>-image-smoke`;
   - the previews ApplicationSet.
4. **Its network** (ADR 0174): in the app namespace every pod is denied all traffic but DNS, Prometheus's scrape and the paths in `deploy/platform/network-policies`. Who calls the new service, and what it calls, are paths to add there, at both ends, with their lines in `deploy/test/render.sh`'s table (runbook `network-policies.md`). `make deploy` fails on a `*_URL` to another service that no path allows.
5. **Check it:** `make <name> <name>-image-smoke`, then `make check` and `make deploy`.
6. **Describe it** in `docs/architecture.md` (CLAUDE.md → Documentation map), commit (`feat: …`), push, and open the pull request. Its `image` job pushes to the repositories from step 2, and its preview runs `<name>` with the others (`pr-<number>`, docs/runbooks/previews.md).
7. **Merge.** Main's build pushes `rarebit/<name>:main-<sha7>`, and the promotion pull request writes `deploy/envs/prod/<name>/image-tags.yaml` for the first time. It merges itself when ci-ok passes (ADR 0084).
8. **Where it runs next:**
   - prod: Argo CD deploys it on the next sync;
   - kind: at the next `make kind-up`, which builds its image.

## Diagnose (first 5 minutes)

| Symptom | Cause and fix |
|---|---|
| `refused: … exists already` | The name is taken in `apps/`, `deploy/apps/`, `catalog/` or `docs/runbooks/`. Pick another. |
| `refused: … would replace what the Makefile has`, or `a check named … exists` | The name is a make target or variable, or a CI check: the service's targets would replace it (a `check` service would empty `make check`). Pick another. |
| `refused: … has no image repositories yet` | Step 3 before step 1: the name isn't in `image_services` on this branch. Merge step 1's pull request and branch from main again. |
| `refused: … expected one … was it reformatted?` | One of the five files plat edits isn't where it expects (the marker comments in ci.yml and the Makefile, the previews list, `image_services`, `checks:` as the last key). Put it back, or fix `platform/cli/src/plat/new_service.py` and its tests in the same pull request. |
| `make check` fails: `image <name>: a check of its name` or `image <name>: its ECR repositories` | A service with a Dockerfile but no check, or no ECR repositories: what `plat new-service` writes. Add what's missing. |
| The `image` job fails at the push: `RepositoryNotFoundException`, or `no identity-based policy allows` | Step 2 isn't applied yet, or only `_global/ecr` is (docs/runbooks/ecr.md). Apply it from main, then re-run the failed jobs (`gh run rerun <run id> --failed`). |
| The `preview` job fails: `no digest for <name>` | Its `image` job failed. Fix that, then re-run the failed jobs. |
| Prod's Application `<name>` has a ComparisonError about `image.tag` | No pin yet: main's build of `<name>` failed, or its promotion hasn't merged. Read the `image` and `promote` jobs of main's run. |
| `plat env up` stops: `deploy/envs/prod/<name>/image-tags.yaml pins no main-<sha7>@sha256 image` | The same: up won't start a prod that can't run every service. Merge the promotion first. |
| kind's Application `<name>` has no image tag | kind deploys main's services but builds images only at `make kind-up`: run it again. |

## Roll back or escalate

To remove a service that shouldn't exist, one pull request removes its folders and its places in ci/checks.yaml, ci.yml, the Makefile and the previews list (its name may stay in `image_services`). What that leaves behind:
- **Its Application goes, its workloads stay:** the services ApplicationSet keeps what an Application it stops generating deployed (ADR 0058). A person deletes them by label (CLAUDE.md rule 2): `kubectl -n rarebit delete deploy,svc,sa,pdb,servicemonitor -l app.kubernetes.io/name=<name>`.
- **Its ECR repositories stay:** `prevent_destroy` keeps them, so removing them is a person's deliberate change in `_global/ecr`.

## Prevention

`ci/test-changed-checks.sh` (in `make check`) fails a service with a Dockerfile that has no check or no image repositories, and `deploy/test/render.sh` fails one that previews don't run. `plat`'s tests run both steps on a copy of the repository and `ci/test-changed-checks.sh` after each.
