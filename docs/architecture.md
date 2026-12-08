# Architecture

Components and data flow. The **Status** column says what exists today; everything else is the design the code is being built toward. See [CLAUDE.md](../CLAUDE.md) for the rules every component follows, and [docs/adr/](adr/) for why each choice was made.

**Diagrams:** [diagrams/rarebit-platform.drawio](diagrams/rarebit-platform.drawio) is the one editable source, with five pages, each exported to an SVG by [diagrams/export.sh](diagrams/export.sh): [runtime](diagrams/runtime.svg), [delivery](diagrams/delivery.svg), [CI runners](diagrams/ci-runners.svg), [many agents](diagrams/agents.svg), and [CI, runners and agents end to end](diagrams/ci-end-to-end.svg). Edit them in draw.io and export again when this page's components change. A short page per area, with its decisions and numbers: [the tour](tour/README.md).
## Components

| Component | Technology | Role | Status |
|---|---|---|---|
| `native/hebrew-normalize` | C++20 static library, C API | Normalizes answers and matches them against word-list entries ([README](../native/hebrew-normalize/README.md), ADRs 0008–0011) | built |
| `apps/validator` | Go, cgo | Checks an answer against the word lists in Postgres, using `hebrew-normalize`: `POST /v1/validate`, `POST /v1/suggest` ("did you mean …?", ADR 0050), `POST /v1/words` (a few random list words for the bots, ADR 0127), and `GET /v1/categories` for the letters each category can play, HTTP/JSON ([README](../apps/validator/README.md), ADR 0013). The same binary runs the `migrate` job (schema migrations and the word-list load, ADRs 0014 and 0016) and later the `rarity` job. Image: distroless, built and smoke-tested locally (ADR 0017). | built (image not in a registry yet) |
| `apps/game` | Node.js, TypeScript, Socket.IO | Server-authoritative rounds. All room, timer and matchmaking state is in Redis, so any pod can serve any room and finish a round another pod started ([README](../apps/game/README.md), ADRs 0019–0021). Quick play can fill a waiting room with scripted bots, whose answers are decided at each round's start and stored with the round (ADR 0127). Image: distroless Node.js, built and smoke-tested locally (ADR 0022). | built (image not in a registry yet) |
| `apps/web` | React, Vite | Hebrew (RTL) UI for phones, built to static files that work under any path prefix (relative asset URLs, the prefix read from the page's own URL; no `BASE_PATH` setting); every screen renders from the room snapshot the game pushes, and the player resumes after a reload or a drain ([README](../apps/web/README.md), ADR 0026). Image: nginx-unprivileged serving the build under any prefix on 8080, `/metrics` on 9113, the rest of the runtime contract in nginx (ADR 0027); hashed assets cached for a year, the page revalidated (ADR 0028); a strict CSP (ADR 0029); built and smoke-tested locally. | built (image not in a registry yet) |
| `apps/bots` | TypeScript, `socket.io-client` | Simulated players that are full protocol clients: the synthetic game (exit 0 or 1), load tests and the chaos observer, judged by failed games; a strategy hook for the test arena's personas ([README](../apps/bots/README.md), ADR 0023). Image: distroless Node.js, built and smoke-tested locally (ADR 0025). Later the bot swarm. | built (image not in a registry yet) |
| `apps/content-agents` | scheduled agents | The answer curator and the category creator: they propose content changes as PRs to `data/` and never write to the database | planned |
| `data/` | JSON files in git | Word lists and categories, changed only by PR ([README](../data/README.md), ADR 0012). Sixteen categories: the six regular ones (ארץ, עיר, חי, צומח, שם, מקצוע) and ten creative ones (דומם, מפורסם, boys' and girls' names, surnames, brands, companies, historical figures, movies, series). | seeded |
| `native/rarebit-cli` | C++ (CMake) | For developers and operators: judges an answer offline from `data/categories` with the validator's rules (a parity test checks they agree), shows normalization keys, and runs the bots image with docker ([README](../native/rarebit-cli/README.md), ADR 0030). Linux build verified; Windows and macOS with the CI matrix. | built (no releases yet) |
| Redis | 8.10 | Room, timer and matchmaking state, Socket.IO fan-out between game pods, the answer-event stream (keys in `apps/game/src/store.ts`, tested against a local container) | used by the game |
| Postgres | 18 | Word lists (schema in `apps/validator`, tested against a local container), answer history, the rarity table | schema for word lists |
| `infra/` | Terraform modules, Terragrunt | The AWS account as code: plain modules applied by a thin Terragrunt layer, one state file per unit ([README](../infra/README.md), ADR 0033), in the one account whose ID every unit checks (ADR 0035). So far, the S3 bucket that holds every unit's state, locked with S3 lockfiles (ADR 0032), and created by Terraform itself (ADR 0034); the image registries, a main and a PR ECR repository per service with immutable tags and lifecycle rules (ADR 0036); Terragrunt never destroys these foundation units (ADR 0037); how CI reaches AWS with no stored keys, an OIDC provider for GitHub Actions and one role per kind of job, trusted by the run's exact claims (ADR 0038); repository policies that only let main's CI role and people push main images (ADR 0040); the names both units need, in one shared file (ADR 0039); the cost budgets and anomaly monitor, imported from the console, emailing an address that stays out of git and out of pull request plans (ADRs 0041, 0042); and prod, created for a work session and destroyed at its end ([runbook](runbooks/eks.md)): a VPC across two zones with a NAT instance instead of a NAT Gateway (ADR 0046), and an EKS 1.37 cluster with its API open only to the operator, one on-demand node for the system pods, Karpenter's IAM and interruption queue for every other node (ADR 0072), and Pod Identity for what calls AWS from the cluster (ADR 0047). A gitops unit installs Argo CD and the root Application, writes what git can't hold on the cluster's Argo CD Secret, and stops (ADR 0070); it makes the cluster's passwords in SSM Parameter Store, write-only, for External Secrets (ADR 0071). Postgres's backups wait in a bucket that outlives every environment, one folder per cluster generation (ADR 0073); so do Alertmanager's two destinations, the Slack webhook's and a heartbeat check's URLs, in SSM, written write-only from a person's shell (ADR 0110). So does the domain players open, if one is set: its Route 53 zone and ACM certificate, which the gitops unit checks is issued before it names the domain on the cluster (ADR 0125). One script brings it all up and tears it down, in order (`platform/env.sh`, ADR 0049), and a nightly CI job runs its teardown unless `KEEP_ALIVE_UNTIL` says otherwise (ADR 0075). | state bucket, registries and CI roles applied (2026-11-26); cost alerts imported (2026-11-27); the CI roles used by the image builds and plans (ADRs 0061, 0062); prod brought up, played end to end and torn down (2026-11-27) |
| `ci/` | YAML, bash (`yq`, `jq`), GitHub Actions | The pull request checks: `.github/workflows/ci.yml` runs `make check` on every change, and each other check in `ci/checks.yaml` when the change touches a path it covers, all through `_make.yml` with the `.mise.toml` pins (a hash-checked mise, no Actions cache, no mise `[env]`); `ci-ok` sums them up as the one check to require, and it and the check picker run only on GitHub-hosted runners (ADRs 0043, 0044, [runbook](runbooks/ci-checks.md)). Which runner each CI job class uses on each OS: `ci/runner-policy.yaml`, resolved once per workflow by `.github/workflows/_runners.yml`, with the repository variables `RUNNER_FLEET` (the kill switch) and `RUNNER_LABEL` (ADR 0005, [runbook](runbooks/ci-runner-fallback.md)). `heavy-build` on Linux and `e2e` on Linux and Windows go to Incredibuild, everything else to GitHub-hosted runners; the classes that hold AWS credentials (`docker`, `tf-plan`) and the one that decides merges (`gate`) never leave them. No workflow names a label but the resolver and the runner measurements (`spike-runner.yml`). Each changed service's image is built, scanned and pushed to ECR (`_build-service.yml`, ADR 0061); the push loads only the image file whose sha256 the build job gave as its output, since any job of the run, a vendor runner's too, can replace an artifact. The browser tests (`tests/e2e`, Playwright) play the whole stack on Linux (ADR 0119), and a fake game server (`tests/fake-game`, `_e2e-fake.yml`) on Linux, Windows and, on `main`, macOS (ADR 0120). An infra change gets a plan and a cost comment (`_tf-plan.yml`, ADR 0062), and Renovate opens the dependency updates (ADR 0063). The C++ code builds and tests on Linux, Windows and macOS (`_build-native.yml`, ADR 0064). `runner-edge.yml` measures each fleet's start-up and compile speed per OS, timed from the Actions API by `plat bench ci` (ADR 0065). | built; `ci.yml` runs the checks (`validator` and the browser tests on Incredibuild), the `runner policy` workflow checks the routing; `ci-ok` is the required check |
| `platform/cli` | Python, Typer, uv | `plat`, the platform's command line ([README](../platform/cli/README.md), ADR 0066): its dependencies locked by uv with a rolling 7-day floor. `plat bench ci`, the runner measurements' timings from the Actions API (ADR 0065); `plat env up` / `down`, `plat status` and `plat doctor` around `platform/env.sh` (ADR 0049); `plat agents run`, many headless Claude Code agents at once, one `agent-task` issue each, each in its own clone in the Linux home under a permission allowlist and an OS sandbox, their commits checked and their pull requests opened by the `rarebit-agents` App (ADRs 0090, 0091), and `plat bench agents`, which replays their commits as bursts of pull requests and measures CI (ADR 0092); `plat new-service`, a new Go service from the golden-path template, wired into CI, the previews and the image registries' list (ADR 0102, [runbook](runbooks/new-service.md)). | built: `bench ci`, `env`, `status`, `doctor`, `agents`, `bench agents`, `new-service` |
| `deploy/` | Helm | One chart for every service and job, `deploy/charts/service`: non-root, read-only, no capabilities, probes and drain timing per service, labels from the catalog, an ALB Ingress in IngressGroup `rarebit` for the game (`/socket.io`) and the web UI (`/`). Values per service in `deploy/apps/`, per environment in `deploy/envs/`, image tags with digests in `image-tags.yaml`; the schema refuses what the golden path doesn't allow, and `make deploy` renders and checks every service (ADR 0045). Argo CD deploys an environment from git: a root app-of-apps syncs `deploy/argocd/apps/`, whose ApplicationSets `platform` (the add-ons in `deploy/envs/<env>/platform/`) and `services` (every folder in `deploy/apps/`) read each cluster's own settings, the branch, the registry and locally built images, from its Argo CD cluster Secret (ADR 0051). In AWS, the same sets deploy prod's add-ons from `deploy/envs/prod/platform/`: the AWS Load Balancer Controller, Karpenter and its NodePool (ADR 0072), External Secrets (ADR 0071), CloudNativePG and Postgres with backups and restore (ADR 0073), kube-prometheus-stack with Alertmanager and the alerts (ADR 0100), Kyverno, KEDA (ADR 0101); every service takes the registry from the cluster (ADR 0070). A third pair of ApplicationSets makes a preview per pull request (see Delivery below, ADRs 0080–0083). | prod installed by hand with Helm (2026-11-27, ADR 0048); kind through Argo CD (2026-11-29): from nothing to a playable game in 6 min 34 s, a bots game through Traefik, and a rolling restart of the game under load with 0 failed games; with Prometheus, Grafana and Kyverno (2026-11-29): from nothing in 8 min 7 s, all 14 Applications Synced and Healthy, the migrate Job done in one pod after 11 waits for Postgres, a bots game whose 10 rounds Prometheus counted, and 0 policy failures in 18 reports; prod not yet (#78) |

## Request path

```
phone ──HTTPS──> ALB (TLS ends here: the domain's ACM certificate, ADR 0125) ──HTTP──> web, game
phone ──HTTPS──> web (static files; the socket path follows the page's path)
phone ──WebSocket──> game ──> validator ──> Postgres (word lists)
                      │           └─ hebrew-normalize (linked in, cgo)
                      └──> Redis (room state, fan-out between game pods)
```

- **Game ↔ phones:** Socket.IO uses the WebSocket transport only. Since every pod reads room state from Redis, no sticky sessions are needed. Every pod sweeps the rooms' deadlines in Redis and advances the ones it gets a lease for, so rounds go on when a pod dies; players resume on another pod with their token (ADRs 0019–0021).
- **Game → validator:** at the end of a round, one call per answer, and the playable categories (`GET /v1/categories`, cached for a minute and shared between game pods through Redis) before each round. In a game with bots, one more call at each round's start for the bots' words (`POST /v1/words`, 1.5 s; without it the bots answer nothing that round, ADR 0127).
  - **Limits on this path (ADR 0128):** each game pod has at most `VALIDATOR_MAX_IN_FLIGHT` calls in flight (32, so at most that many connections) and `VALIDATOR_MAX_QUEUED` waiting (256). It retries connection errors and 502/503/504 after the validator's `Retry-After` plus jitter, within a budget per call (4 s for an answer, under the room's 15 s lease). A circuit breaker stops the calls for 5 s at a time after 5 failures in a row, and answers it can't check go to the room's vote.
  - Each validator replica serves `VALIDATOR_MAX_IN_FLIGHT` API requests at once (32, at least its `DB_MAX_CONNS` of 10) and sheds the next with 503 `busy`, `Retry-After: 1` and `Connection: close` (the retry opens a new connection, so it may reach another replica). Replicas × `DB_MAX_CONNS` stays well under Postgres's `max_connections`.
- **Validator:** one HTTP call per answer. It normalizes the answer once, looks for an exact key match first, then a spelling variant or a one-edit typo among a few candidates ([hebrew-normalize](../native/hebrew-normalize/README.md)), with up to four indexed Postgres queries (ADR 0015). If it can't answer (503, or no ready pod), the game sends the answer to the room vote, as it does for `unknown` answers.

## Local stack

`make up` runs all of it on one machine with docker compose ([compose/](../compose/README.md), ADR 0024): nginx on `127.0.0.1:8080` in front of the web UI's container (`/`) and two game replicas (`/socket.io/`, round robin, no sticky sessions), Redis, the validator, Postgres, and the `migrate` job that loads the word lists. Startup is gated on health: the validator waits for `migrate` to finish, the game for Redis. `make smoke` runs the bots image, which plays a game through nginx (ADR 0025), and `make e2e` plays it in Chromium, Firefox and WebKit as two players would (ADR 0119). On Windows and macOS, which have no Linux containers in CI, the same tests play a fake game server instead (`tests/fake-game`, one Node.js process serving the built UI and the game protocol from memory; `make e2e-fake`, ADR 0120).

## Local Kubernetes

`make kind-up` runs the same services on a kind cluster, deployed the way an environment is ([runbook](runbooks/kind.md), ADRs 0051 and 0052):

```
your checkout ──make──> images ──push──> local registry (localhost:5001) <──pull── kind nodes
GitHub (your branch) <──pull── Argo CD ──> Traefik, CloudNativePG, Postgres, Redis, migrate, validator, game, web,
                                           kube-prometheus-stack, dashboards, alerts, Kyverno, policies, KEDA
phone or bots ──> 127.0.0.1:8090 ──> Traefik ──> web (/) and game (/socket.io)
Prometheus ──scrape /metrics (ServiceMonitors)──> game, validator, web, Kyverno, KEDA ──> Grafana ("Game overview")
Prometheus ──rules (deploy/platform/alerts)──> Alertmanager ──> Slack (incoming webhook, a Secret)
                                                    └──Watchdog, every 1-2 min──> heartbeat check (a Secret) ──email when it stops
SSM /rarebit/global/alerting/* ──External Secrets (prod only)──> the two Secrets in monitoring
KEDA ──sum(game_players_connected) from Prometheus──> HPA ──> game replicas (2 to 4 on kind, 2 to 6 in prod)
Kyverno ──audit pods in rarebit──> PolicyReports
```

The bootstrap installs only Argo CD, and writes what git can't hold onto the cluster's Argo CD Secret: the branch to deploy, the registry, and each image's tag and digest. Traefik serves the same Ingress objects the ALB reads in prod. `make kind-smoke` plays a bots game through it.

- **Metrics (ADRs 0053, 0055):** Prometheus scrapes each service through the ServiceMonitor the shared chart renders when `serviceMonitor.enabled` (kind and prod), and Grafana shows the dashboards in `deploy/platform/dashboards/`.
- **Alerts (ADR 0100):** PrometheusRules in `deploy/platform/alerts/` for the game, the validator, the answer SLO (99% within 250 ms, alerting on its budget burn), Kyverno's new violations and KEDA. Alertmanager routes pages and tickets to one Slack channel through a webhook whose URL is a Secret; each alert links its runbook section, and `make deploy` unit-tests every rule and route.
- **Where alerts go in prod (ADR 0110):** the Slack webhook's URL and a heartbeat check's (healthchecks.io) live in SSM under `/rarebit/global/alerting`, written once from a person's shell by `infra/live/_global/alerting`, so they outlive every teardown. External Secrets reads exactly those two into Alertmanager's Secrets on every up. `Watchdog` pings the heartbeat every minute or two, and the check emails when the pings stop; a failed delivery also reaches the check's failure path.
- **The nightly teardown's trigger (ADR 0118):** a CronJob in prod (namespace `teardown-trigger`) starts `teardown.yml` at 21:17 UTC as the GitHub App `rarebit-teardown-trigger`, whose ID and key External Secrets reads from SSM under `/rarebit/global/teardown-trigger`; GitHub's own schedule for the workflow stays as a second trigger.
- **Autoscaling (ADR 0101):** KEDA scales the game on its players per pod, through a ScaledObject the shared chart renders when `autoscaling.enabled`; the Deployment then has no `replicas`, so Argo CD and the HPA never fight. KEDA's metrics server, which serves the HPA that metric through the cluster's external metrics API, runs two pods with a PodDisruptionBudget, so a node drain never takes the API down (ADR 0112). KEDA's operator may change only the CA of its own APIService and webhook, and write no Job: a native admission policy holds it to that (ADR 0105).
- **Network policies (ADR 0108):** kind's network plugin and prod's VPC CNI both enforce NetworkPolicies. Prod gets eight: seven ingress-only, Alertmanager's (Prometheus, its reloader and Grafana only) and Argo CD's (a default deny plus each component's callers), and the teardown trigger's, which admits nothing in and lets out only DNS and HTTPS. Nothing selects the app namespace's pods yet (#72), nor any pod the API server calls (webhooks, KEDA's metrics API).
- **Policies (ADR 0054):** Kyverno checks the app namespace's pods against the golden path's rules in `platform/policies/`. It reports, it doesn't block, and the webhooks that check the app's resources fail open.

## Delivery

Promotion and previews ([runbook](runbooks/previews.md)):

```
main build ──push──> ECR rarebit/<svc>:main-<sha7> ──promote job (promoter App)──> PR promote/main-<sha7>
   └─ pins image-tags.yaml by digest, auto-merge ──ci-ok──> main ──Argo CD──> the environment

PR build ──push──> ECR rarebit/pr/<svc>:pr-<n>-<sha7> ──preview job──> previews branch: pr-<n>.yaml (commit + digests)
                                                        └─ first time: label preview
Argo CD (previews sets: clusters with rarebit/previews × open PRs labeled preview × pr-<n>.yaml)
   ├─ pr-<n>-base: namespace pr-<n>, quota, network policies, Ingress, Postgres, Redis password   (cluster's branch)
   └─ pr-<n>:      validator, migrate, game, web, redis, at the PR's commit, with its images     (PR's commit)
Argo CD Notifications (previews App) ──comment──> the PR: http://pr-<n>.preview.localhost:8090 (kind)
PR closed or unlabeled ──> both Applications go, and the namespace with everything in it
```

- **Promotion (ADR 0084):** each main build that pushed images opens one pull request as the promoter GitHub App, pinning the new digests in each environment's `image-tags.yaml` (a new service's first pin makes the file, ADR 0102), never backwards, and turns on auto-merge. `ci/promotion-guard.sh` keeps a `promote/` branch to those files; the deploy check renders the new pins. Argo CD rolls the environment out from git.
- **Previews (ADRs 0080–0082):** a pull request from this repository that changes what a preview runs builds every image the services in `deploy/apps` run (`ci/services.sh`, ADR 0102); CI then writes the preview's state, its commit and each image by digest, on the `previews` branch, so a preview never points at an image that isn't pushed. The base, its guardrails, renders from the cluster's own branch; the services from the pull request's commit, in a project that allows only the shared chart's workload kinds. Each preview has its own host (ADR 0080), its own Postgres and Redis, a quota with no load balancer or node port, and a default-deny network policy with DNS. The janitor (`.github/workflows/previews.yml`) drops closed pull requests' state and ends previews idle for 48 hours.
- **On kind (ADR 0085):** previews are on when the previews App's key is configured and AWS answers; the nodes pull CI's images from ECR through a local mirror holding a 12-hour token. In AWS they wait for a domain (ADR 0080).

## Content changes

```
content agents / contributors ──PR──> data/ ──> data CI ──> preview ──> review ──> merge ──> validator image build ──> validator migrate Job ──> Postgres
```

Word lists and categories change only by pull request; the `validator migrate` Job is the only writer of content into the database. It computes each entry's keys with the same library `serve` uses on answers, and replaces the lists in one transaction (ADR 0014). The lists ship inside the validator image, so a content change is a new image, rolled out like a code change (ADR 0018).

## Data pipeline

```
game ──> Redis Stream (answer events) ──> ingest ──> Postgres (answers, partitioned by month)
                                                       └─> rarity job ──> rarity table ──> game (cached)
```

Rarer valid answers score more. The rarity table comes from every game's answer history: players' answers only, since bots' answers never enter the stream (ADR 0127).

Today only the first step runs: the game writes the stream (capped at about 100,000 entries, in a Redis that keeps nothing on disk), and nothing reads it yet. Players are told what is kept, and for how long, on the web UI's privacy page (`apps/web/src/legal.ts`, at `#privacy`): a change to what the game keeps changes that page in the same pull request.

## Every service

The runtime contract is in [CLAUDE.md](../CLAUDE.md) → Rules, rule 7:
- `/healthz`, `/readyz` (false while draining), `/metrics`, `/version`;
- JSON logs to stdout;
- config from environment variables, validated at startup;
- graceful drain on the image's stop signal (SIGTERM, or SIGQUIT for nginx);
- non-root with a read-only root filesystem.
