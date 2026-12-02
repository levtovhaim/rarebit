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

**`plat new-service <name> --description … --owner … --tier …` writes a service from one template**, `platform/cli/src/plat/templates/service`. It writes nothing when anything is wrong: the name, the owner, the tier, the description, a file that exists, or a place it edits that isn't where it expects. The template is a Go HTTP service:
- **The runtime contract:** `/healthz`, `/readyz` (503 while draining), `/metrics`, `/version`, JSON logs, settings checked at start, and a drain on SIGTERM.
- **Its image:** a static binary on distroless static, non-root, with a read-only root filesystem. An image smoke test checks all of that the way Kubernetes runs it.
- **Its own make targets** in `apps/<name>/service.mk`, which the root Makefile includes.
- **The shared chart's values**, a catalog entry and a runbook.

Go because its image is the smallest, with no runtime to patch, and its one dependency (`client_golang`) is the validator's, at the validator's versions. Another language gets a template of its own when a service needs one.

**The platform finds services by their folders.** `ci/services.sh` lists them for ci.yml, `preview-state.sh`, kind and `env.sh`:
- **an image CI builds** is an `apps/<name>/Dockerfile`, built when the check of the same name is picked;
- **a deployed service** is a `deploy/apps/<service>` whose image is `rarebit/<image>`;
- **a preview runs** every deployed service's image;
- **`_build-service.yml`** takes any service name with a Dockerfile; a name with no ECR repository fails at the push.

**Three lists stay in files whose format can't read folders**, and `new-service` edits each of them:
- **ci/checks.yaml, plus a job in ci.yml and ci-ok's `needs`:** `ci/test-changed-checks.sh` checks they agree;
- **the previews ApplicationSet:** `deploy/test/render.sh` checks it lists every service in `deploy/apps`;
- **`image_services` in `infra/live/_global/shared.hcl`:** the ECR map is built from it, and `ci/test-changed-checks.sh` checks it lists exactly the services with a Dockerfile.

Each edit looks for one exact place in its file (a marker comment in ci.yml) and refuses when the file was reformatted. `plat`'s tests check those places in the real files, then run `ci/test-changed-checks.sh` on a copy of the repository the command wrote into.

**A service's first promotion writes its pin.** `ci/promote.sh` pins each image in every environment whose images git pins (all but kind and preview), and makes `image-tags.yaml` when there isn't one (ADR 0084).

**The image repositories need a person's apply** (CLAUDE.md rule 2). `new-service` adds the name to `image_services`, and prints the commands: `_global/ecr`, then `_global/github-oidc`. They run from the pull request's branch, before CI can push its images.

**render.sh checks every template service's shutdown timing:** the grace period outlasts preStop + `DRAIN_DELAY` + `SHUTDOWN_TIMEOUT` + 3 s, at the template's defaults.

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
| A YAML library in `plat` to edit the lists | It adds a dependency, and still rewrites comments and layout. Exact text anchors plus the repository's own tests are enough for three files. |
| Copier or cookiecutter templates | A dependency for what `str.replace` and a leftover-placeholder check do in 20 lines, with no prompts to drive in CI. |

## Consequences

- **Good:**
  - one command writes 15 files and edits 4, and the four-name lists are gone;
  - a service added by hand that misses its check or its repositories fails `make check`;
  - a new service's image builds, scans, gets a preview and reaches prod with no other change.
- **Accepted:**
  - the template is Go only;
  - the image repositories are a manual apply before the pull request's images can be pushed;
  - between a new service's merge and its first promotion (a few minutes), its prod Application can't render, since it has no tag, and `plat env up` refuses until the promotion merges;
  - kind deploys a new service once `make kind-up` builds its image;
  - each service owns its copy of the template from then on: a fix to the template doesn't reach services made before it.
- **Follow-ups:** a second template if a service needs another language; `plat new-service` reading `catalog/README.md`'s tiers instead of its own list.
