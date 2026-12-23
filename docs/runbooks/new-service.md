# Runbook: a new service

- **Alert(s):** none (a procedure)
- **Service:** the platform: `plat new-service` (`platform/cli`, ADR 0102)
- **Severity:** none
- **Last fired on purpose:** not an alert

How a new service gets from `plat new-service` to the server players use (and to prod on AWS, when it's up), and what to look at when a step stops. The path is the same one every other change takes: checks, preview, merge, promotion, Argo CD.

## The path

One pull request (ADRs 0102, 0185). Run `plat` in WSL, with mise's tools.

1. **The service:** on a new branch from main,

   ```bash
   git switch -c feat/<name> origin/main
   cd platform/cli && uv run plat new-service <name> \
     --description "One sentence: what it does." --owner <github-login> --tier <1|2|3>
   ```

   `--dry-run` lists what it would write. It refuses, and writes nothing, when the name is taken: a service, a make target or variable, a CI check. It writes:
   - the service in `apps/<name>/`: a Go HTTP service with the runtime contract, its Dockerfile, tests and image smoke test;
   - its chart values in `deploy/apps/<name>/` and `deploy/envs/{kind,prod,preview}/<name>/`;
   - `catalog/<name>.yaml` and `docs/runbooks/<name>.md`.

   **It doesn't write the server's values yet:** add `deploy/envs/ovh/<name>/values.yaml` by hand, like `ingest`'s there. Without it Argo CD still deploys the service on the server, but Prometheus doesn't scrape it.

   It also adds the service to:
   - `ci/checks.yaml` and `.github/workflows/ci.yml`: its check, and ci-ok's `needs`;
   - the root Makefile: `make <name>`, `make <name>-image` and `make <name>-image-smoke`;
   - the previews ApplicationSet.
2. **Its network** (ADR 0174): in the app namespace every pod is denied all traffic but DNS, Prometheus's scrape and the paths in `deploy/platform/network-policies`. Who calls the new service, and what it calls, are paths to add there, at both ends, with their lines in `deploy/test/render.sh`'s table (runbook `network-policies.md`). `make deploy` fails on a `*_URL` to another service that no path allows.
3. **Check it:** `make <name> <name>-image-smoke`, then `make check` and `make deploy`.
4. **Describe it** in `docs/architecture.md` (CLAUDE.md → Documentation map), commit (`feat: …`), push, and open the pull request. Its `image` job makes the package `rarebit/<name>` with its first push.
5. **Make the package public,** once: an owner of the organization, by hand ([images.md](images.md#make-a-package-public)). Until then no cluster can pull it, and the preview's `<name>` pod waits in `ImagePullBackOff`. After that the preview runs `<name>` with the others (`pr-<number>`, docs/runbooks/previews.md).
6. **Merge.** Main's build pushes `rarebit/<name>:main-<sha7>`, and the promotion pull request writes `deploy/envs/ovh/<name>/image-tags.yaml` and `deploy/envs/prod/<name>/image-tags.yaml` for the first time. It merges itself when ci-ok passes (ADR 0084).
7. **Where it runs next:**
   - the server: Argo CD deploys it on the next sync;
   - prod on AWS: the same, while a session is up;
   - kind: at the next `make kind-up`, which builds its image.

## Diagnose (first 5 minutes)

| Symptom | Cause and fix |
|---|---|
| `refused: … exists already` | The name is taken in `apps/`, `deploy/apps/`, `catalog/` or `docs/runbooks/`. Pick another. |
| `refused: … would replace what the Makefile has`, or `a check named … exists` | The name is a make target or variable, or a CI check: the service's targets would replace it (a `check` service would empty `make check`). Pick another. |
| `refused: … expected one … was it reformatted?` | One of the four files plat edits isn't as it expects (the marker comments in ci.yml and the Makefile, the previews list, `checks:` as the last key). Put it back, or fix `platform/cli/src/plat/new_service.py` and its tests in the same pull request. |
| `make check` fails: `image <name>: a check of its name` | A service with a Dockerfile but no check, which `plat new-service` writes. Add it. |
| The `image` job warns `A private package`, or `<name>`'s pod waits in `ImagePullBackOff` | Step 5 isn't done yet. |
| The `preview` job fails: `no digest for <name>` | Its `image` job failed. Fix that, then re-run the failed jobs. |
| Prod's Application `<name>` has a ComparisonError about `image.tag` | No pin yet: main's build of `<name>` failed, or its promotion hasn't merged. Read the `image` and `promote` jobs of main's run. |
| `plat env up` stops: `deploy/envs/prod/<name>/image-tags.yaml pins no main-<sha7>@sha256 image` | The same: up won't start a prod that can't run every service. Merge the promotion first. |
| kind's Application `<name>` has no image tag | kind deploys main's services but builds images only at `make kind-up`: run it again. |

## Roll back or escalate

To remove a service that shouldn't exist, one pull request removes its folders and its places in ci/checks.yaml, ci.yml, the Makefile and the previews list. What that leaves behind:
- **Its Application goes, its workloads stay:** the services ApplicationSet keeps what an Application it stops generating deployed (ADR 0058). A person deletes them by label (CLAUDE.md rule 2): `kubectl -n rarebit delete deploy,svc,sa,pdb,servicemonitor -l app.kubernetes.io/name=<name>`.
- **Its package stays,** with every image pushed. An owner deletes it in the package's settings.

## Prevention

`ci/test-changed-checks.sh` (in `make check`) fails a service with a Dockerfile that has no check, and `deploy/test/render.sh` fails one that previews don't run. `plat`'s tests run it on a copy of the repository, and `ci/test-changed-checks.sh` after it.
