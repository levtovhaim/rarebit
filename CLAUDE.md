# Rarebit: a real-time Hebrew word game on an internal developer platform

**Rarebit** is a multiplayer word game in the style of **Eretz Ir (ארץ עיר)**, played from phones: in a private room with a room code, or in public quick play with other players. The rarer your valid answer, the more points it scores. Players see it as **tiktakot** (טיק טאק אות): that name is only in the UI (`apps/web`), and `rarebit` stays the name everywhere else (code, images, infra, docs). Around it is an internal developer platform (IDP) built so many contributors, human or AI agent, can ship in parallel safely. It includes:
- golden-path templates
- one shared Helm chart
- reusable CI
- GitOps
- a preview environment per PR
- policy guardrails
- observability
- cost controls

## Architecture
- `apps/web`: React + Vite static UI (Hebrew, RTL), served by nginx-unprivileged. One build and one image work under any path prefix: the page reads its prefix from its own URL, so there's no `BASE_PATH` setting.
- `apps/game`: Node.js + TypeScript + Socket.IO (websocket transport only). Rounds are server-authoritative. **All room and matchmaking state is in Redis**, so any pod can serve any room. Nicknames and answers pass an offensive-word filter. Answer events go to a Redis Stream for the data pipeline.
- `apps/validator`: Go. Checks answers against the word lists in Postgres, using `native/hebrew-normalize` through cgo for normalization and fuzzy matching. The same image runs the `migrate` and `rarity` jobs.
- `apps/bots`: TypeScript simulated players: load tests, synthetic monitoring, and the test arena's personas and bot swarm.
- `apps/content-agents`: scheduled agents (answer curator, category creator) that propose content changes as PRs to `data/`. They never write to the database.
- `native/`: C++ (CMake + CMakePresets), built and tested on Linux (gcc), Windows (MSVC) and macOS (clang).
  - `hebrew-normalize`: Hebrew normalization (niqqud, final letters, spelling variants), Unicode NFC/NFD, fuzzy matching
  - `rarebit-cli`: a cross-platform command-line tool (word check, local bots runner); tagged releases ship signed binaries for all three OSes
- `data/`: word lists and categories as files. Content changes only by PR: data CI → preview → review → merge queue → a new validator image → its `validator migrate` Job.
- `ci/runner-policy.yaml`: which runner each job class (`heavy-build`, `docker`, `e2e`, `tf-plan`, `light`) uses on each OS.
- `platform/cli`: `plat`, the golden-path CLI (Python + Typer, locked by uv with a rolling 7-day floor, ADR 0066). Commands so far: `bench ci` (runner timings from the Actions API, ADR 0065), `status`, `doctor`, `env up/down`, `agents run/clean/settings`, `bench agents` (ADRs 0090–0092) and `new-service` (ADR 0102); to come: `cost`.
- `platform/server.sh`: the game's server, one rented machine with k3s, set up over SSH (`platform/server/` holds what it installs there); Argo CD deploys the environment `ovh` on it (ADRs 0187, 0188).
- `deploy/`: one generic Helm chart (`charts/service`), Argo CD's app-of-apps and ApplicationSets (`argocd/`: platform, services and previews), per-env values and add-ons (`envs/<env>/`, with the add-ons' values in `platform/<addon>/values.yaml`, and one environment's own on top in `values-<env>.yaml`, named by `envValues` in its add-on file; `envs/preview/` is the preview layer), a preview's base (`preview/`: its namespace, quota, network policies, Ingress, Postgres), Grafana's dashboards (`platform/dashboards/`), the app namespace's NetworkPolicies (`platform/network-policies/`: deny all but each path, at both ends; ADR 0174), and the local kind cluster (`kind/`). The Kyverno policies Argo CD deploys are in `platform/policies/` at the repo root.
- `infra/`: plain Terraform modules (`infra/modules`) plus a thin Terragrunt live layer (`infra/live`), for AWS on demand; the server isn't in it.
- `tests/`: the browser tests in `tests/e2e` (Playwright: Chromium, Firefox and WebKit at phone size; in CI on Linux against the whole stack, ADR 0119), the fake game in `tests/fake-game` that they also play on Linux, Windows and macOS (one Node process: the built UI and the game's protocol from memory, ADR 0120), arena scenarios, balance simulations, and the content agents' eval set.
- Data pipeline: game → Redis Stream → ingest worker → Postgres (answers partitioned by month, with retention) → `rarity` job → a versioned rarity table, which the game reads through a cache. How often each list word was answered per month is public at `/answer-counts.json` on the server, and `answer-counts.yml` saves it daily on the branch `answer-counts` (ADR 0192): counts only, up to yesterday. Never merge or delete that branch. A word that isn't listed and that players accepted by vote in two games is public at `/voted-words.json`, and `voted-words.yml` proposes it for `data/` in one pull request from the branch `words/voted` (ADR 0195): a human reads every word and merges it by hand, never auto-merge.
- Runtime: the environment `ovh`, one rented server with k3s, always on, at https://tiktakot.app (ADRs 0187, 0188, `docs/tour/04-runtime.md`), with:
  - an nftables fence (TCP 22, 80 and 443) and Traefik with a Let's Encrypt certificate
  - CloudNativePG and Redis, on the server's disk and in its memory
  - kube-prometheus-stack, Kyverno, Loki and Alloy; no KEDA, a fixed two game pods
- Runtime on demand: the environment `prod` on AWS EKS in eu-central-1 (Frankfurt), the game's home until 2026-12-23, now off to save cost, kept working and started by a person for a session (ADR 0186, `docs/legacy/aws-eks.md`), with:
  - Karpenter spot nodes
  - one shared ALB (AWS Load Balancer Controller, IngressGroup), on plain HTTP at its own address, since prod on AWS has no domain (`prod_domain`, empty by default; ADR 0186); with one, on HTTPS (Route 53, ACM; ADR 0125) and with a static standby page while prod is down (`_global/standby-page`; ADR 0161)
  - CloudNativePG and Redis
  - External Secrets (SSM Parameter Store)
  - kube-prometheus-stack, Kyverno, KEDA
  - Loki and Alloy: the game's and the validator's logs, kept 24 hours in the cluster (ADR 0139)
- CI: GitHub Actions. Each job's runner comes from `ci/runner-policy.yaml` through the reusable workflow `.github/workflows/_runners.yml` (ADR 0005): every class runs on GitHub-hosted runners, the policy's only fleet (ADR 0184; until 2026-12-22 some ran on Incredibuild's, `docs/legacy/incredibuild-runners.md`), and the classes in `github_only` (they hold credentials, or decide merges) never leave them, whatever fleet is added. `.github/workflows/ci.yml` runs `make check` on every pull request, plus each check in `ci/checks.yaml` whose paths the change touches, through `_make.yml` with the `.mise.toml` pins, installed only from `mise.lock`, without mise's `[env]` and without the Actions cache (ADRs 0043, 0044, 0164); `ci-ok` sums them up and is the one check to require (#69). The `native` check builds and tests the C++ code on Linux and Windows for every pull request (ADR 0064), and the `e2e-fake` check plays the browser tests against the fake game there (ADR 0120); on macOS both run in `macos.yml`, twice a week and by hand, since GitHub often has no Mac free and a dropped job turns a whole run red (ADR 0191). A red `ci-ok` on main, or a failed macOS test there, opens one issue for every failed check, or comments on the open one (ADR 0132). Each changed service's image is built, scanned with Trivy and pushed to its public package on GitHub's container registry by `_build-service.yml` (`pr-<number>-<sha7>` from a pull request, `main-<sha7>` from main), with the job's own token (ADRs 0061, 0185), and the push loads only the image file whose sha256 the build job gave as its output, since any job of a run can replace an artifact; a PR that changes what a preview runs builds every image the services in `deploy/apps` run, then CI writes its preview's state on the `previews` branch (ADR 0082), and a main build that pushed images opens a promotion PR (ADR 0084); and an infra change gets a Terraform plan and an Infracost estimate as pull request comments from `_tf-plan.yml` (ADR 0062), and the plan fails when a unit moved without its state (ADR 0173); both only while `AWS_ENABLED` is `true` (ADR 0186). Renovate opens the dependency updates, never younger than 7 days (ADR 0063). A new check is a line in `ci/checks.yaml`, a job in `ci.yml` and an entry in `ci-ok`'s `needs`. The services are their folders (`ci/services.sh`, ADR 0102): an image is an `apps/<name>/Dockerfile`, built when the check of the same name runs, and a deployed service a `deploy/apps/<service>`; a new one comes from `plat new-service`. Repo variables:
  - `AWS_ENABLED`: only the exact value `true` lets CI use AWS (the Terraform plan, the nightly teardown) and `env.sh up` start; unset, those jobs say so and pass (a teardown someone started fails), and `make infra` still checks every module and unit with no account (ADR 0186, runbook `docs/runbooks/aws-on-demand.md`)
  - `RUNNER_FLEET` (`policy`, or a fleet in the policy: `github` is the only one) forces one fleet: a fallback only once the policy has a second one (runbook `docs/runbooks/ci-runner-fallback.md`, written together with `ci/runner-policy.yaml`)
  - `RUNNER_LABEL`, when set, overrides the runner label for Linux jobs: one of the Linux labels in the policy, and with `RUNNER_FLEET=github` only a GitHub-hosted one
- Test arena: every PR labeled `preview` gets its preview played by AI personas and scripted bots, tested in browsers on three OSes, and hit with pod kills during play. One PR comment reports the results; a failed game blocks the merge. A scheduled exploratory QA agent also tests previews and opens issues (it can't push).
- LLM use (arena personas, content agents, exploratory QA) has a per-run token cap, a monthly cap and a kill switch (repo variable `LLM_ENABLED`).

## Commands
- `mise install`: install the pinned tool versions from `.mise.toml`, each checked against its checksum in `mise.lock`. A version bump regenerates the lock in the same PR (`mise lock <tool>`, ADR 0164); CI installs only what the lock holds. Inside the repo, mise also sets `AWS_PROFILE=rarebit`; check `aws sts get-caller-identity` before any AWS command.
- `make check`: lint and tests. Today it lints every file (gofmt included) and runs the permission-gate tests, the dependency age-scan tests, the CI script tests (`ci/test-*.sh`: the runner policy, the check picker and `ci-ok`), the `env.sh` and `aws-empty.sh` tests (`platform/test-env.sh`, `platform/test-aws-empty.sh`) and the word-list check (`data/tools/check_data.py`, with its tests); it narrows to what changed once there's enough to test. Every pre-commit hook is local and runs a tool from `.mise.toml`, so pre-commit installs nothing itself (ADR 0172). Run it before every commit.
- `make infra`: with no AWS credentials at all, for every module in `infra/modules`, `terraform validate`, `terraform test` against a mocked AWS provider and its example's `validate` (lock files read-only); then it validates every Terragrunt unit in `infra/live` with a placeholder account ID and admin address and no backend, checks that each refuses an empty account ID and waits 10 minutes for the state lock, and that no `_global` unit can be destroyed unless it's named (ADR 0186). Run it whenever `infra/` changes. Real units read the account ID from `RAREBIT_AWS_ACCOUNT_ID` in `.mise.local.toml`, which git ignores (`infra/README.md` → Setup).
- `make native`: build and test the C++ code in `native/` for the current OS (the library and `rarebit-cli`), using its CMake preset (on Windows without `make`: the three `cmake --preset windows-msvc` steps from `native/`). `make check` doesn't build C++: run `make native` whenever `native/` changes. When the validator's matching rules or `rarebit-cli check` change, run the parity test too: `bash native/rarebit-cli/tests/parity.sh` (needs `make up` and `make bots-image`).
- `make cli`: install `plat`'s locked dependencies and run its tests (`platform/cli`). Run it whenever `platform/cli` changes. `cd platform/cli && uv run plat bench ci` reads the runner measurements (`runner-edge.yml`, run by hand) from the Actions API, with `gh`'s login.
- `plat agents run --count N`: N headless Claude Code agents at once, one open `agent-task` issue each, each in its own clone in the Linux home (`~/.local/share/rarebit-agents`), under a permission allowlist and Claude Code's OS sandbox, with no GitHub credential (ADR 0091). `plat` checks each one's commits (based on main, made by the agent, no protected path, no secret) and pushes and opens its PR as the `rarebit-agents` App (ADR 0090). Refused unless the repo variable `LLM_ENABLED` is `true`, and stopped within 30 s once it isn't (ADR 0114); every agent has a dollar and a turn cap, and the run is refused past the monthly cap ($10 by default). Before a run that bills, say what it costs and get a human's yes. `plat bench agents --from <run> --burst N` replays N of a run's commits as N PRs at once on the current `RUNNER_FLEET` and records every CI job (ADR 0092). Runbook `docs/runbooks/agents.md`.
- `make validator`: build the library for cgo, then `go vet`, `go test -race` and `go build` in `apps/validator` (Linux; macOS unverified; on Windows in WSL). `make validator-integration` adds the Postgres tests against a throwaway container. Run both whenever `apps/validator` or `native/` changes. `make validator-image-smoke` builds the container image and runs it non-root and read-only against a throwaway Postgres: run it whenever `apps/validator`, `native/` or `data/categories/` changes.
- `make game`: `npm ci` (install scripts disabled), type check, unit tests and build in `apps/game`. `make game-integration` runs the Redis tests, with several game servers as pods, against a throwaway Redis container. Run both whenever `apps/game` changes. `make game-image-smoke` builds the game image and runs it non-root and read-only against a throwaway Redis: run it whenever `apps/game` changes too (after `make game`, which installs its test client).
- `make web`: `npm ci`, type check, unit tests and `vite build` in `apps/web` (static files in `dist/`). Run it whenever `apps/web` changes. `make web-image-smoke` builds the web image (nginx-unprivileged) and checks it non-root and read-only: the runtime contract, caching and security headers, any path prefix, the graceful stop. Run it whenever `apps/web` changes too. `cd apps/web && npm run dev` serves the UI on http://localhost:5173 against the local stack (`make up`), reloading on every edit.
- `make bots`: `npm ci`, type check, unit tests and build in `apps/bots`. `make bots-integration` plays the bots against two real game servers (`apps/game/dist`), a throwaway Redis and a fake validator, including a server killed and one drained mid-round. Run both whenever `apps/bots` or `apps/game` changes (after `make game`). `make bots-image-smoke` builds the bots image and checks its contract: run it whenever `apps/bots` or `data/categories/` changes.
- `plat new-service` (in `platform/cli`, `uv run`; ADR 0102, runbook `docs/runbooks/new-service.md`): a new service in one pull request. `plat new-service <name> --description … --owner … --tier …`: a Go service from the golden-path template, wired into CI, the Makefile and the previews; after CI's first push, an owner makes its image package public once (`docs/runbooks/images.md`, ADR 0185); who calls it and what it calls are paths added to `deploy/platform/network-policies` (ADR 0174). Each such service has `make <name>` (vet, `go test -race`, build) and `make <name>-image-smoke` (its image run non-root and read-only: contract, endpoints, drain): run both whenever `apps/<name>` changes. `make ingest-integration` runs the ingest worker against a throwaway Redis and Postgres (the validator's migrations applied): the game's events in, rows out, a consumer killed before and after its commit, a lost stream, a drain; run it whenever `apps/ingest` or the validator's migrations change (ADRs 0177, 0178).
- `make up` / `make smoke` / `make down`: local stack with docker compose (`compose/`): Postgres, migrate, the validator, Redis, two game replicas and the web UI behind nginx on 127.0.0.1:8080 (play there); `smoke` = the bots image plays a full game through it.
- `make e2e`: the browser tests (`tests/e2e`, Playwright, ADR 0119) against the stack `make up` started: two players in a private room on Chromium, Firefox and WebKit at phone size, failing on any CSP violation or uncaught error, and on any WCAG 2 A/AA violation axe finds on a screen of a game (ADR 0126). Start the stack with short games: `RAREBIT_ROUND_SECONDS=5 RAREBIT_MAX_ROUNDS=2 make up e2e`, then `make down`. Once per machine, the browsers' system libraries: `sudo npx playwright install-deps` in `tests/e2e`. Run it whenever `apps/web`, `apps/game`, `compose/` or `tests/e2e` changes. Runbook `docs/runbooks/e2e.md`.
- `make e2e-fake`: the same browser tests against the fake game (`tests/fake-game`, ADR 0120), with no Docker and no stack: it builds the web UI, starts the fake on 127.0.0.1:8081 and plays the suite with `E2E_TARGET=fake` (`@stack` tests skipped); on Windows, `bash tests/fake-game/run-e2e.sh` in Git Bash. `cd tests/fake-game && npm test` runs the fake's own tests. Run both whenever `tests/fake-game` or `tests/e2e` changes; a change to the game's protocol may need one in the fake.
- `make deploy`: `helm lint` the shared chart, render every service in `deploy/apps` with it, validate the manifests with kubeconform against prod's Kubernetes version (the one `infra/live/prod/eks` sets, which kind runs too), and check them against the golden path and each service's shutdown timing (`deploy/test/render.sh`, ADR 0045). It also checks each environment's add-ons: every add-on chart renders at its pinned version with every image by digest and nothing outside its project's namespaces, and the Kyverno policies and ServiceMonitors validate against the CRD schemas in `deploy/test/schemas/`. Argo CD's chart is checked the same way, and `deploy/argocd` validates against Argo CD's own CRD schemas, taken from that chart, with its guards checked (ADRs 0058, 0060). The alerts too (`deploy/test/alerts.sh`, ADR 0100): `promtool check rules` and `promtool test rules` on `deploy/platform/alerts` (each alert fires in one test and stays quiet in another, and links its runbook section), and `amtool` on Alertmanager's config and routes. Then the chart's own tests (ADR 0057): its unit tests (helm-unittest, `deploy/charts/service/tests/`), `ct lint` with each sample values file in the chart's `ci/`, and kube-linter on every rendered service, with every built-in check except those `deploy/test/kube-linter.yaml` excludes, each with its reason. Run it whenever `deploy/`, `catalog/` or `platform/policies/` changes.
- `make kind-up` / `make kind-smoke` / `make kind-down`: local Kubernetes (kind, `deploy/kind/kind.sh`, ADRs 0051, 0052): a local registry with the images built from your checkout, Argo CD, then everything else from your branch as pushed to GitHub (push first); `kind-smoke` = bots play a full game through it. It changes Docker on this machine only, never AWS. Run it whenever `deploy/argocd/`, `deploy/kind/`, `deploy/envs/kind/`, `deploy/platform/` or `platform/policies/` changes. Runbook `docs/runbooks/kind.md`.
- `plat doctor`: verify tools, versions, AWS identity and kube context.
- `plat env up` / `plat env down`: create or destroy the AWS platform. **A human runs it or approves the exact command** (rule 2). It runs `bash platform/env.sh up` / `down` (ADR 0049), which you can also run yourself; `plat status` (or `bash platform/env.sh status`) shows what exists (read-only), and `plat doctor` checks this machine; runbook `docs/runbooks/eks.md`. `up` applies `network`, `eks` and `gitops`, which installs Argo CD and stops; Argo CD deploys the rest from git (ADR 0070). A nightly workflow (`teardown.yml`) runs `down --yes`, while `AWS_ENABLED` is `true` and unless the repo variable `KEEP_ALIVE_UNTIL` is later (ADR 0075); prod starts it itself at 21:17 UTC from a CronJob, since GitHub's schedule often skips a night (ADR 0118).
- `bash platform/aws-empty.sh list` / `empty`: what can bill in the AWS account (read-only), and destroying it, for good. **Only a human runs `empty`,** at a terminal (rule 2, ADR 0186, runbook `docs/runbooks/aws-on-demand.md`).
- `bash platform/server.sh install` / `secrets` / `up` / `backup` / `restore-test` / `status`: the game's server (ADRs 0187, 0188, runbook `docs/runbooks/server.md`). `install` puts k3s and its firewall there, or upgrades k3s; `secrets` asks for what git can't hold; `up` installs Argo CD, which deploys `deploy/envs/ovh` from git; the backups are off until someone sets a storage for them (ADR 0189), and then `backup` backs the database up now; `restore-test` restores that into a throwaway database and compares the rows; `status` only reads. **A human runs all but `status` or approves the exact command** (rule 2). The server's address, user and key are in `.mise.local.toml` only. `bash platform/test-server.sh` (part of `make check`) tests the script with stubs.
- PR labels: `preview` is the PR's preview environment (`pr-<n>.preview.localhost:8090` on kind, ADRs 0080–0082). CI adds it after pushing the PR's images the first time, for a PR that changes what a preview runs; remove it to end the preview. Runbook `docs/runbooks/previews.md`. `arena:full` will add the full persona tournament.

## Rules for every contributor (humans and agents)
1. **PRs only.** Never push to `main`. One issue = one small PR. Use Conventional Commits (`feat:`, `fix:`, `chore:`, `docs:`, `ci:`, `infra:`).
2. **Infra-changing commands need a human's decision.** Never run these on your own:
   - `terraform` or `terragrunt` `apply`/`destroy`/`import`/`state`/`force-unlock`/`refresh`/`taint`/`untaint`, and `init -migrate-state`
   - `plat env up` / `plat env down`, and `bash platform/env.sh up` / `down`
   - `bash platform/aws-empty.sh empty`, and anything with `RAREBIT_DESTROY_UNIT` set (it lifts the destroy guards, ADR 0186)
   - `bash platform/server.sh install` / `secrets` / `up` / `backup` / `restore-test`, and any other change to the server over SSH
   - `gh workflow run teardown.yml` (it takes prod down from CI, ADR 0075)
   - `kubectl apply`/`delete` outside your own preview namespace
   - `helm install`/`upgrade`/`uninstall`/`rollback`
   - any `aws` command that creates, changes or deletes something

   A human runs the command, or approves that exact command when Claude Code prompts for it (`.claude/settings.json`; bypass mode is disabled, so the prompt can't be skipped). Say what it costs per hour before asking. With no human at the prompt (a headless run), propose the command in the PR instead (ADR 0007). Read-only `aws` and `gh api` calls run without a prompt through `.claude/hooks/readonly-gate.sh`, alone or joined by `;` or `&&`, after a `cd` into the repo, and piped into text filters; `aws` used only as text (a grep pattern, a file name) gets no decision from it (ADRs 0006, 0170). Add a test row when you change it.
3. **Use the golden path:**
   - new services via `plat new-service`
   - deploy with `deploy/charts/service` (its `values.schema.json` must pass)
   - CI through the reusable workflows in `.github/workflows/_*.yml`

   Don't copy-paste pipelines or charts.
4. **Pin everything:**
   - GitHub Actions by full commit SHA
   - base images by digest
   - Terraform providers and modules by version
   - Helm charts by version
5. **No secrets in git, ever.** Config comes from env vars. Secrets come from External Secrets (SSM). CI reaches AWS only through GitHub OIDC; there are no static keys.
6. **Cost guardrails:**
   - no NAT Gateways (we use a NAT instance)
   - no new load balancers (join IngressGroup `rarebit`)
   - no EKS version in extended support
   - every AWS resource tagged through provider `default_tags`
   - Infra PRs must show an Infracost diff (from CI while `AWS_ENABLED` is `true`)
7. **Runtime contract for every service:**
   - endpoints: `/healthz` (liveness), `/readyz` (readiness; false while draining), `/metrics` (Prometheus), `/version` (git SHA)
   - JSON logs to stdout
   - config validated at startup
   - graceful drain on the image's stop signal: SIGTERM, or SIGQUIT for nginx, whose SIGTERM is a fast stop (ADR 0027)
   - runs as non-root with a read-only root filesystem
8. **Docs move with the code.** An architecture change needs an ADR in `docs/adr/`. An ops change needs a runbook in `docs/runbooks/`. An incident or chaos finding gets a postmortem in `docs/postmortems/`.
9. **Don't bypass checks.** No `--no-verify`, no disabled tests, no skipped scanners. Fix the cause, or open an issue explaining why not.
10. **When unsure, stop and ask** in the issue or PR instead of guessing.

## Conventions
- Code, comments, commits and docs are in English. Player-facing UI strings are in Hebrew (RTL), all in one locale file, `apps/web/src/locales/he.ts` (ADR 0136).
- Images: one public package per service, `ghcr.io/levtovhaim/rarebit/<service>`, tagged `pr-<number>-<sha7>` for PRs and `main-<sha7>` for main (ADR 0185). A tag there can be moved, so nothing trusts one: CI never pushes over a tag, and everything runs by digest. Images don't expire.
- Promotion: after each main build that pushed images, CI opens a promotion PR as the promoter GitHub App (branch `promote/main-<sha7>`, ADR 0084) with auto-merge on. It changes only `image-tags.yaml` files under `deploy/envs/` (`ci/promotion-guard.sh` fails ci-ok otherwise). They are the one path under `deploy/` without a code owner (`.github/CODEOWNERS`), so promotions merge without a human; anything else in `deploy/` requests review. A promotion pins only `main-` images, by digest (`main-<sha7>@sha256:...`). The same App opens the pull request of `words/voted`; from that branch, and only from it, the guard admits words added to the list "Voted in by players" of an existing category file and to `data/voted-words-refused.json`, nothing else (ADR 0195).
- Kubernetes labels: `app.kubernetes.io/name`, `app.kubernetes.io/part-of=rarebit`, `owner`, `tier`. The values of `owner` and `tier` come from the service's `catalog/<service>.yaml` (`catalog/README.md` defines the tiers).
- Terraform: each module has a `README.md` (terraform-docs), `examples/basic` (works with plain `terraform`), `versions.tf` and tests in `tests/`. Live config lives only in `infra/live`.
- Tests: the Go validator uses table-driven tests; game and bots use vitest; the C++ code uses GoogleTest through CTest; Terraform modules use `terraform test` with a mocked provider (`mock_provider`), so no test reaches AWS; game e2e runs through `apps/bots`, browser e2e through Playwright. An integration suite (Redis, Postgres) fails when its service's URL is missing in CI (`CI`) or under a `make *-integration` target (`RAREBIT_REQUIRE_INTEGRATION`), and skips with a banner anywhere else; a test about a deadline moves the deadline instead of sleeping until it (ADR 0133).
- C++ (`native/`): C++20, warnings as errors, built with the CMake preset for the OS (`make native`). Each library is a static archive with a C API, so cgo links it without C++ name mangling (ADRs 0009–0011).
- Line endings: LF everywhere (`.gitattributes`).

## Worktrees and parallel work
- Worktrees live **outside** the main checkout: `git worktree add ../rarebit-agents/<branch> -b <branch> origin/main`.
- Never create `.worktrees/` or `.claude/worktrees/` inside the repo. Local, untracked config must not leak into other workspaces.
- One agent = one worktree = one branch = one PR. Clean up with `git worktree remove` when the PR is merged or closed. Headless agents started by `plat agents run` get their own clones instead, outside every checkout (ADR 0091); `plat agents clean <run>` removes them.

## Documentation map (docs-sync-reviewer enforces these couplings)
| Doc | Purpose | Update in the same PR when |
|---|---|---|
| `README.md` | what it is, quickstart, highlights | user-visible behavior, commands or setup change |
| `docs/architecture.md` | components and data flow | a service, dependency or network path changes |
| `docs/diagrams/` | the five platform pictures (one draw.io source, an SVG per page from `export.sh`) | a component, a delivery or CI path, or the agents' path changes |
| `docs/tour/*.md` | one short page per area: what, why, how it fails, numbers | the area's design, its ADRs or its measured numbers change |
| `docs/legacy/*.md` | how something ran before, with its diagrams, and how to bring it back (ADR 0190) | a part of the platform is replaced or switched off, or what a page says still works stops working |
| `docs/adr/NNNN-*.md` | one decision each | a tool or pattern is chosen or reversed. Write a new ADR; supersede old ones, don't edit them. |
| `docs/runbooks/*.md` | how to operate and fix | an alert, failure mode or ops procedure is added or changed |
| `docs/postmortems/*.md` | incidents and chaos findings | after every incident or chaos experiment |
| `docs/cost.md` | cost model vs actuals | the server's plan, instance types, sizing or always-on resources change |
| `docs/benchmarks/*.md` | measured results | CI, load or agent experiments are re-run |
| `catalog/<service>.yaml` | owner, tier, SLOs, runbook link | a service is added or renamed, or its SLOs change |
| `CLAUDE.md` | rules for all contributors | a convention or workflow changes |

## Skills and reviewers
| When | Use |
|---|---|
| Before claiming anything works | `verification-before-completion` |
| Bugs and incidents | `systematic-debugging` |
| Parallel work | `using-git-worktrees` + `dispatching-parallel-agents` |
| Adding or bumping any dependency | `dependency-versioning` |
| UI work in `apps/web` | `frontend-design` while building; `web-design-guidelines` to review it |
| Before merge (one round per PR, before any apply) | `cleanup`. It dispatches, in parallel, `security-reviewer`, `resilience-reviewer` or `auditor` as the diff needs, and one `convention-compliance-reviewer` on a cheaper model that also runs the `docs-sync-reviewer` checklist. |
| Infra, CI and cost changes | `auditor` (`.claude/agents/auditor.md`); address its CRITICAL and HIGH findings |

## Review
Infra, CI, Argo CD, policy, `plat` CLI, ADR and quality-gate paths have code owners (`.github/CODEOWNERS`), so GitHub requests their review on every PR that touches them. Approval is **not enforced yet**: the `main` ruleset requires a PR but no approvals, and a human merges every PR by hand. Headless agents now have their own GitHub identity, the `rarebit-agents` App (ADR 0090), which no ruleset lets bypass. Required approval and code-owner review are the next step. Until then, never merge your own PR unless a human tells you to.
