# 0102. New services come from one template, and the platform finds services by their folders

- **Status:** accepted
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **CLAUDE.md rule 3 says new services come from `plat new-service`**, which didn't exist. A service added by hand touches about 15 files: its code, image and tests, the shared chart's values per environment, the catalog, a runbook, CI.
- **Seven places named the four services by hand:**
  - ci.yml's preview decision and image list;
  - `_build-service.yml`'s allowlist;
  - `ci/preview-state.sh`;
  - kind's image build;
  - `platform/env.sh`'s image check;
  - ECR's repository map in `shared.hcl`.

  The previews ApplicationSet named them too. A new service missing from one of them fails late, and in a different way each time: its image is never built, or never pushed; a preview lacks its digest; or kind deploys it without a tag.
- **A new service never reached prod.** `ci/promote.sh` replaced pins that existed, and nothing wrote a service's first `image-tags.yaml`.
- **The runtime contract (rule 7) is the same for every service**, and the existing ones each wrote their own.

## Decision

**A new service is two pull requests, both from `plat new-service`.** It writes nothing when anything is wrong: the name, the owner, the tier, the description, a file that exists, or a place it edits that isn't where it expects. A name that is already a make target or variable, a CI check or a job is refused at the first step.
1. **`plat new-service <name> --repositories-only`** adds the name to `image_services` in `infra/live/_global/shared.hcl`, and nothing else. The pull request is infra only: its plan comment shows the two repositories and the CI roles' new grants. A person applies `_global/ecr` and `_global/github-oidc` from main once it merges (CLAUDE.md rule 2), never from an unmerged branch: `github-oidc` holds every CI role's trust and permission policies.
2. **`plat new-service <name> --description … --owner … --tier …`** refuses until step 1 is on the branch. It writes the service from one template, `platform/cli/src/plat/templates/service`. The template is a Go HTTP service:
   - **The runtime contract:** `/healthz`, `/readyz` (503 while draining), `/metrics`, `/version`, JSON logs, settings checked at start, and a drain on SIGTERM.
   - **Its image:** a static binary on distroless static, non-root, with a read-only root filesystem. An image smoke test checks all of that the way Kubernetes runs it.
   - **Its make targets** (`<name>`, `<name>-image`, `<name>-image-smoke`), written into the root Makefile above a marker, where the Makefile's code owners review them. Never a file under `apps/` that the Makefile includes: `apps/` has no code owner, and an included file can replace any target, `make check` included.
   - **The shared chart's values**, a catalog entry and a runbook.

Go because its image is the smallest, with no runtime to patch, and its one dependency (`client_golang`) is the validator's, at the validator's versions. Another language gets a template of its own when a service needs one.

**The platform finds services by their folders.** `ci/services.sh` lists them for ci.yml, `preview-state.sh`, kind and `env.sh`:
- **an image CI builds** is an `apps/<name>/Dockerfile`, built when the check of the same name is picked;
- **a deployed service** is a `deploy/apps/<service>` whose image is `rarebit/<image>`;
- **a preview runs** every deployed service's image;
- **`_build-service.yml`** takes any service name with a Dockerfile; a name with no ECR repository fails at the push.

**Four lists stay in files whose format can't read folders**, and `new-service` edits each of them:
- **ci/checks.yaml, plus a job in ci.yml and ci-ok's `needs`:** `ci/test-changed-checks.sh` checks they agree;
- **the root Makefile:** the service's targets, above a marker;
- **the previews ApplicationSet:** `deploy/test/render.sh` checks it lists every service in `deploy/apps`;
- **`image_services` in `infra/live/_global/shared.hcl`:** the ECR map is built from it, and `ci/test-changed-checks.sh` checks every service with a Dockerfile is in it. A name may be listed before its Dockerfile exists (step 1) or after it's gone (`prevent_destroy` keeps the repositories).

Each edit looks for one exact place in its file (a marker comment in ci.yml and the Makefile) and refuses when the file was reformatted. `plat`'s tests check those places in the real files, then run both steps on a copy of the repository and `ci/test-changed-checks.sh` after each.

**A service's first promotion writes its pin.** `ci/promote.sh` pins each image in every environment whose images git pins (all but kind and preview), and makes `image-tags.yaml` when there isn't one (ADR 0084). It runs `ci/promotion-guard.sh` on the paths it plans before it makes a branch.

**render.sh checks the shutdown timing of every service of ours without rules of its own**, at the template's settings and defaults: the grace period outlasts preStop + `DRAIN_DELAY` + `SHUTDOWN_TIMEOUT` + 3 s.

This supersedes, in part:
- ADR 0036 (the repository list is `image_services`);
- ADR 0061 (which services: any with a Dockerfile);
- ADRs 0081 and 0082 (a preview builds and runs every image of the services in `deploy/apps`, not three named ones);
- ADR 0084 (the promotion writes a service's first pin).

## Alternatives considered

| Option | Why not |
|---|---|
| A runbook checklist for adding a service | It's what we had: 15 files by hand, and nothing fails until CI, a preview or prod finds the missing one. |
| A generic `services` check in CI, one job for every template service | One job can't tell which service changed, and image builds are picked by check name: every change would build and promote every template service. |
| Read the service list from the catalog everywhere (Terraform included) | The catalog has entries without images (Postgres, Redis, the bots' job). And infra would follow a docs folder: removing an entry would plan to destroy ECR repositories, which `prevent_destroy` refuses. |
| A YAML library in `plat` to edit the lists | It adds a dependency, and still rewrites comments and layout. Exact text anchors plus the repository's own tests are enough for four files. |
| Each service's make targets in `apps/<name>/service.mk`, included by the root Makefile | `apps/` has no code owner and isn't an agent's protected path, and an included file can replace any target or variable: a `check:` there would turn the lint gate into a no-op with only a warning (the security review of this change). |
| One pull request, with the repositories applied from its branch before merge | Whatever that branch has in `shared.hcl` and `infra/modules/github-oidc` would reach the CI roles before review, and an abandoned branch would leave repositories main doesn't list. |
| Copier or cookiecutter templates | A dependency for what `str.replace` and a leftover-placeholder check do in 20 lines, with no prompts to drive in CI. |

## Consequences

- **Good:**
  - two commands write 14 files and edit 5, and the four-name lists are gone;
  - a service added by hand that misses its check or its repositories fails `make check`;
  - a new service's image builds, scans, gets a preview and reaches prod with no other change.
- **Accepted:**
  - the template is Go only;
  - a new service takes two pull requests, and a person's apply from main between them;
  - between a new service's merge and its first promotion (a few minutes), its prod Application can't render, since it has no tag, and `plat env up` refuses until the promotion merges;
  - kind deploys a new service once `make kind-up` builds its image;
  - each service owns its copy of the template from then on: a fix to the template doesn't reach services made before it.
- **Follow-ups:** a second template if a service needs another language; `plat new-service` reading `catalog/README.md`'s tiers instead of its own list.
