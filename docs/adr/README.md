# Architecture decision records

One decision per record. An accepted ADR is never edited; a reversal is a new ADR that supersedes it. New ADRs start from [0000-template.md](0000-template.md).

## Start here: ten decisions that shape the platform

1. [0005](0005-ci-runner-fleets-by-job-class.md): each CI job's runner comes from its job class, and jobs that hold credentials never leave GitHub-hosted runners.
2. [0104](0104-incredibuild-for-checks-past-the-break-even.md): a Linux check goes to Incredibuild only past the measured break-even.
3. [0043](0043-pull-request-checks-by-path-with-ci-ok.md): pull requests run the checks their paths need, summed up in one required check, `ci-ok`.
4. [0061](0061-ci-builds-scans-and-pushes-the-images.md): CI builds, scans and pushes the images, reaching AWS through OIDC.
5. [0045](0045-one-helm-chart-for-every-service.md): every service deploys with one Helm chart.
6. [0070](0070-terraform-bootstraps-argo-cd-then-stops.md): Terraform installs Argo CD and stops; Argo CD deploys the rest from git.
7. [0051](0051-argo-cd-deploys-each-environment-from-git.md): one layout of ApplicationSets for every environment.
8. [0084](0084-promotion-pull-requests-from-a-github-app.md): each main build is promoted to prod by a pull request that pins images by digest.
9. [0090](0090-agents-hold-no-github-credential.md): agents hold no GitHub credential; `plat` checks and publishes their work.
10. [0114](0114-agent-spend-capped-at-10-dollars-with-a-live-off-switch.md): agents' spend is capped, and one switch stops a run in progress.

## By area

| Area | Decisions | Tour |
|---|---|---|
| CI and runners | 0005, 0043, 0044, 0061–0065, 0067, 0103, 0104, 0119, 0120, 0126, 0132, 0133, 0138 | [01](../tour/01-ci-golden-path.md), [02](../tour/02-ci-runners.md) |
| Infrastructure as code | 0001, 0002, 0032–0042, 0046, 0047 | [03](../tour/03-infrastructure-as-code.md) |
| Runtime on EKS | 0048, 0049, 0070–0073, 0075, 0109, 0118, 0125, 0135, 0143 | [04](../tour/04-runtime-on-eks.md) |
| GitOps, promotion and previews | 0045, 0051, 0057, 0058, 0060, 0080–0086, 0124 | [05](../tour/05-gitops-promotion-previews.md) |
| Observability, alerts and autoscaling | 0053, 0055, 0059, 0100, 0101, 0105–0107, 0110, 0112, 0113, 0140, 0141 | [06](../tour/06-observability-alerts-autoscaling.md) |
| Security and policy | 0006, 0007, 0054, 0108 | [07](../tour/07-security-and-policy.md) |
| Many agents | 0004, 0090–0092, 0114–0117 | [09](../tour/09-many-agents.md) |
| Developer experience | 0003, 0024, 0025, 0052, 0066, 0102 | [10](../tour/10-developer-experience.md) |
| The game and its services | 0008–0023, 0026–0031, 0050, 0056, 0121, 0122, 0123, 0127, 0134, 0136, 0137, 0142, 0144, 0147, 0148 | [architecture](../architecture.md) |

## All decisions

| # | Decision | Status |
|---|---|---|
| [0001](0001-aws-region-eu-central-1.md) | Run on AWS in eu-central-1 (Frankfurt) | accepted; the live-layer path superseded by 0033 |
| [0002](0002-cli-credentials-aws-login.md) | Short-lived CLI credentials with `aws login`, no access keys | accepted |
| [0003](0003-tool-versions-with-mise.md) | Pin tool versions in one place with mise | accepted |
| [0004](0004-llm-provider-claude-api.md) | Use the Claude API for LLM features, Haiku for volume and Sonnet for curation | accepted |
| [0005](0005-ci-runner-fleets-by-job-class.md) | Route CI jobs to a runner fleet by job class | accepted; the class `gate` added to `github_only` by 0043, the cache rule made stricter by 0044, the 10-minute queue rule of the runner policy check narrowed by 0067, the `e2e` class on Linux moved to Incredibuild by 0119, and on Windows by 0120 |
| [0006](0006-agent-permission-gate.md) | Gate aws and gh api calls with an allowlist hook, not ask rules | accepted |
| [0007](0007-infra-changes-by-human-approval.md) | Infra-changing commands run with a human's approval of the exact command | accepted |
| [0008](0008-hebrew-normalization-without-icu.md) | Normalize Hebrew with generated Unicode tables, not ICU | accepted |
| [0009](0009-cpp-toolchain-cmake-presets.md) | Build the C++ code as C++20 with CMake presets, one per OS | accepted |
| [0010](0010-c-api-at-the-cgo-boundary.md) | Expose native libraries to Go through a C API on a static archive | accepted |
| [0011](0011-googletest-through-fetchcontent.md) | Test C++ with GoogleTest, fetched by CMake and pinned by hash | accepted |
| [0012](0012-word-lists-as-json-per-category.md) | Keep word lists as one JSON file per category, each list with its own source and license | accepted; an open-data list goes last and holds only words no other list has since 0137 |
| [0013](0013-validator-http-json-api.md) | Serve validation as an HTTP/JSON API | accepted |
| [0014](0014-migrations-and-content-load-in-the-validator.md) | Run schema migrations and the word-list load from the validator binary, as a Job | accepted |
| [0015](0015-validator-lookups-from-postgres.md) | Look up Postgres on every validation, and include the database in readiness | accepted |
| [0016](0016-own-migration-runner.md) | Apply migrations with a small runner in the validator, not a migration tool | accepted |
| [0017](0017-validator-image-distroless-cc.md) | Build the validator image in two stages and link glibc and libstdc++ dynamically, on distroless cc | accepted |
| [0018](0018-word-lists-in-the-validator-image.md) | Ship the word lists in the validator image | accepted |
| [0019](0019-game-state-in-redis.md) | Keep game state and matchmaking in Redis, changed only by compare-and-set | accepted |
| [0020](0020-game-client-protocol.md) | Speak to game clients in Socket.IO events with acknowledgements, resume tokens and server deadlines | accepted; `game:end` comes after the last round's results pause since 0121; the answer acknowledgement, `room:resume` and `room:sync` carry the answer locked in since 0122; `room:rematch` and the snapshot's `rematch` added by 0123; `quickplay:bots` and the players' `bot` flag added by 0127 |
| [0021](0021-game-timers-swept-with-leases.md) | Run game timers from a deadline set that every pod sweeps, under per-room leases | accepted |
| [0022](0022-game-image-distroless-nodejs.md) | Run the game image on distroless Node.js, with Node itself as PID 1 | accepted |
| [0023](0023-bots-protocol-clients-judged-by-failed-games.md) | Build the bots as real protocol clients with a strategy hook, and judge runs by failed games | accepted |
| [0024](0024-local-stack-with-compose-and-nginx.md) | Run the local stack with docker compose, two game replicas behind nginx | accepted; the `make smoke` bullet superseded by 0025 |
| [0025](0025-bots-image-and-smoke-from-it.md) | Ship the bots as an image, and run `make smoke` from it | accepted |
| [0026](0026-web-ui-static-bundle-from-the-snapshot.md) | Build the web UI as one static bundle that renders from the room snapshot | accepted |
| [0027](0027-web-image-nginx-any-path.md) | Serve the web UI from its own nginx-unprivileged image, under any path prefix | accepted; the base image superseded by 0031 |
| [0028](0028-web-caching.md) | Cache the web UI's hashed assets for a year, and revalidate the page on every load | accepted; a missing asset's 404 without Cache-Control, and the rollout gap left to the chart, superseded by 0147 |
| [0029](0029-web-security-headers.md) | Send a strict Content-Security-Policy and security headers on every web response | accepted; `Strict-Transport-Security` comes from the load balancer since 0125 |
| [0030](0030-rarebit-cli-in-cpp.md) | Write rarebit-cli in C++, judging answers offline with the validator's rules | accepted |
| [0031](0031-web-image-slim-base-with-pinned-alpine-updates.md) | Build the web image on the slim nginx-unprivileged base, with pinned Alpine security updates | accepted |
| [0032](0032-terraform-state-in-s3-with-native-locking.md) | Keep Terraform state in one S3 bucket with native locking | accepted; locking for pull request plans superseded by 0038 |
| [0033](0033-terragrunt-live-layer-over-plain-modules.md) | A thin Terragrunt live layer over plain Terraform modules | accepted |
| [0034](0034-terraform-creates-its-own-state-bucket.md) | Terraform creates its own state bucket: the first apply on local state, then a migration | accepted |
| [0035](0035-account-id-out-of-git.md) | Keep the AWS account ID out of git: an environment variable locally, a masked secret in CI | accepted |
| [0036](0036-ecr-repository-per-service.md) | Private ECR repositories per service, separate for main and PR images, with immutable tags and lifecycle rules | accepted; who may push to and delete from the main repositories superseded by 0040; the repository list by 0102 |
| [0037](0037-no-terragrunt-destroy-in-global.md) | Terragrunt's destroy command never runs in the account's foundation units | accepted |
| [0038](0038-github-oidc-roles.md) | GitHub Actions reaches AWS through OIDC, with one role per kind of job, trusted by exact claims | accepted; the plan role's reading of every unit's state superseded by 0042 |
| [0039](0039-shared-names-for-global-units.md) | Names that several `_global` units need are written once, in `_global/shared.hcl` | accepted |
| [0040](0040-ecr-repository-policies.md) | ECR repositories enforce who may push and delete with deny-only repository policies, and people keep both as break-glass | accepted |
| [0041](0041-cost-alerts-imported.md) | The cost budgets and anomaly monitor are Terraform, imported from the console, not recreated | accepted |
| [0042](0042-private-state-units.md) | A unit whose state holds personal data is private: its value comes from the environment, and pull request plans can't read it | accepted |
| [0043](0043-pull-request-checks-by-path-with-ci-ok.md) | Pull requests run lint and the checks their changes need, summed up in one check, ci-ok | accepted |
| [0044](0044-ci-tools-from-mise-without-its-env.md) | CI installs the tools pinned in .mise.toml with a hash-checked mise, puts them on PATH without mise's [env], and restores no cache | accepted |
| [0045](0045-one-helm-chart-for-every-service.md) | Every service deploys with one Helm chart, its values layered by service, environment and image tag | accepted |
| [0046](0046-vpc-with-a-nat-instance.md) | Each environment's VPC: two zones, public and private subnets, a NAT instance instead of a NAT Gateway | accepted |
| [0047](0047-eks-cluster-shape.md) | An environment's EKS cluster: a private-node cluster with an API restricted to the operator, a small on-demand node group, and Pod Identity | accepted; the node group's size superseded by 0072 |
| [0048](0048-platform-add-ons-by-hand-until-argo-cd.md) | Until Argo CD, the in-cluster add-ons and the services are installed by a person with Helm, from pinned versions and values in git | superseded by 0070 |
| [0049](0049-prod-up-and-down-as-one-script.md) | Prod's bring-up and teardown are one bash script, which `plat env` will call | accepted |
| [0050](0050-did-you-mean-on-submit.md) | "Did you mean …?" right after an answer is sent: the closest list word, within two edits | accepted |
| [0051](0051-argo-cd-deploys-each-environment-from-git.md) | Argo CD deploys each environment from git: an app-of-apps with two ApplicationSets, which read each cluster's own settings from its Argo CD cluster Secret | accepted; the migrate Job retrying until Postgres answers superseded by 0056, and prune removing a whole service by 0058 |
| [0052](0052-local-kubernetes-on-kind.md) | The local Kubernetes environment is a kind cluster with Traefik and a local registry, running images built from the checkout | accepted |
| [0053](0053-metrics-with-kube-prometheus-stack.md) | Metrics come from kube-prometheus-stack, slimmed down to Prometheus, Grafana and kube-state-metrics | accepted; Alertmanager off superseded by 0100 |
| [0054](0054-policies-as-code-with-kyverno-audit-first.md) | The golden path's rules run in the cluster as Kyverno ValidatingPolicies, in Audit mode first, with the resource webhooks failing open | accepted |
| [0055](0055-servicemonitors-from-the-shared-chart-and-dashboards-in-git.md) | Each service is scraped through a ServiceMonitor from the shared chart, and Grafana's dashboards are ConfigMaps in git | accepted; the ServiceMonitor's sync wave 1 superseded by 0059 |
| [0056](0056-migrate-waits-for-its-database.md) | `validator migrate` waits for its database itself, and the Job's retries are for real failures | accepted |
| [0057](0057-chart-unit-tests-ct-lint-and-kube-linter.md) | The shared chart has unit tests (helm-unittest), ct lint and kube-linter, alongside render.sh's own checks | accepted |
| [0058](0058-services-keep-their-workloads-when-their-application-goes.md) | The services ApplicationSet keeps a service's workloads when its Application goes, as the platform set does | accepted |
| [0059](0059-servicemonitor-in-the-workloads-sync-wave.md) | A service's ServiceMonitor syncs in the same wave as its workload | accepted |
| [0060](0060-retried-syncs-take-the-latest-commit.md) | A retried sync takes the latest commit (`retry.refresh`) | accepted |
| [0061](0061-ci-builds-scans-and-pushes-the-images.md) | CI builds, scans and pushes each changed service's image, taking its AWS role through OIDC with no third-party action | accepted; which services superseded by 0102; the push loads the image only with the build job's hash since 0120 |
| [0062](0062-terraform-plans-and-infracost-on-pull-requests.md) | Pull requests that change infra/ get a Terraform plan and an Infracost estimate as one comment each, from a read-only role | accepted |
| [0063](0063-dependency-updates-with-renovate.md) | Dependency updates come from Renovate, with a 7-day minimum release age | accepted |
| [0064](0064-native-code-built-on-linux-windows-and-macos.md) | CI builds and tests the C++ code on Linux, Windows and macOS, each with its own CMake preset | accepted; macOS on pull requests superseded by 0103, native's Linux runner by 0104 |
| [0065](0065-runner-measurements-from-the-actions-api.md) | The runner measurements run in their own workflow, and their timings come from the Actions API, not from the jobs | accepted |
| [0066](0066-plat-cli-in-python-with-typer-and-uv.md) | `plat`, the platform's command line, is Python with Typer, its dependencies locked by uv with a rolling 7-day floor | accepted |
| [0067](0067-runner-policy-check-accepts-a-dropped-probe-whose-label-is-proven.md) | The runner policy check accepts a probe GitHub dropped, when another probe proved its label | accepted |
| [0070](0070-terraform-bootstraps-argo-cd-then-stops.md) | In AWS, Terraform installs Argo CD and the root Application, then stops; Argo CD deploys everything else from git | accepted; the domain joins the cluster Secret by 0125 |
| [0071](0071-secrets-from-ssm-through-external-secrets.md) | The cluster's secrets come from SSM Parameter Store through External Secrets; Terraform makes them write-only | accepted |
| [0072](0072-karpenter-nodes-spot-first.md) | Karpenter starts the nodes, spot first, on the instance types the account's plan allows; one managed node holds the system pods | accepted |
| [0073](0073-postgres-backups-by-cluster-generation.md) | Postgres backs up to S3 continuously, each cluster to its own generation's folder, and a new cluster restores from the last one | accepted |
| [0075](0075-nightly-teardown-from-ci.md) | A nightly CI job takes prod down unless KEEP_ALIVE_UNTIL says otherwise, with a role that may remove only what's tagged prod | accepted; `IfExists` for IAM and the network superseded by 0109; GitHub's schedule as the only trigger by 0118 |
| [0080](0080-a-hostname-per-preview.md) | Each preview has a hostname of its own, under a preview domain that never serves production | accepted |
| [0081](0081-a-preview-per-pull-request.md) | A preview per pull request: two Applications in its own namespace, the base from the cluster's branch and the services from the pull request | accepted; the three images superseded by 0102 |
| [0082](0082-preview-state-from-ci-by-digest.md) | CI publishes what each preview runs, its commit and its images by digest, on a previews branch, once the images are pushed | accepted; the three images superseded by 0102 |
| [0083](0083-preview-comments-from-argo-cd-as-a-github-app.md) | Argo CD comments each preview's address and state on its pull request, as a GitHub App that may only read pull requests and write comments | accepted |
| [0084](0084-promotion-pull-requests-from-a-github-app.md) | After each main build, a GitHub App opens a pull request that pins the new images by digest, and it merges itself when ci-ok passes | accepted; a service's first pin by 0102 |
| [0085](0085-kind-pulls-pr-images-through-an-ecr-mirror.md) | On kind, previews pull CI's images from ECR through a local mirror that holds a 12-hour token | accepted |
| [0086](0086-a-native-admission-fence-for-previews.md) | Previews are fenced by a native ValidatingAdmissionPolicy that checks what Argo CD writes into them | accepted |
| [0090](0090-agents-hold-no-github-credential.md) | Agents hold no GitHub credential: `plat` checks their commits and publishes them as a GitHub App limited to contents and pull requests | accepted |
| [0091](0091-agents-run-under-an-allowlist-and-an-os-sandbox.md) | Agents run in their own clones in the Linux home, under a permission allowlist and an OS sandbox | accepted; what the sandbox hides, and the seeded pre-commit cache, corrected by 0115 |
| [0092](0092-agent-load-on-ci-measured-by-replaying-their-commits.md) | What many agents do to CI is measured by replaying their commits as bursts of pull requests, the same commits on every fleet | accepted; the $30 monthly cap and the switch read only at the start superseded by 0114 |
| [0100](0100-alerts-from-git-with-alertmanager-and-a-burn-rate-slo.md) | Alerts come from git as PrometheusRules, are unit-tested offline, and go through Alertmanager to one Slack channel; the game's first SLO alerts on its budget burn | accepted; its NetworkPolicy risk in prod closed by 0108; the webhook's Secret made by hand and `Watchdog` going nowhere superseded by 0110; its minimum-traffic follow-up settled by 0113 |
| [0101](0101-the-game-scales-on-players-with-keda.md) | The game scales on its players per pod with KEDA, and the chart leaves replicas to it | accepted; the operator's rights on every APIService and webhook as an accepted risk superseded by 0105; the metrics server as one pod superseded by 0112; no replicas before the cluster serves KEDA's kind superseded by 0107 |
| [0102](0102-new-services-from-one-template-found-by-their-folders.md) | New services come from one template with `plat new-service`, and the platform finds services by their folders | accepted |
| [0103](0103-macos-builds-on-main-not-on-pull-requests.md) | The macOS build runs on `main` and in manual runs, not on pull requests: GitHub's macOS pool drops jobs, and a red build on `main` opens an issue | accepted; its report job renamed `report-on-main` and widened to `e2e-fake` by 0120, then replaced by one report for every check by 0132 |
| [0104](0104-incredibuild-for-checks-past-the-break-even.md) | A Linux check runs on Incredibuild when its median on GitHub-hosted runners is past the break-even (about 90 s): `validator` stays, `native` moves to GitHub-hosted | accepted |
| [0105](0105-keda-operator-fenced-by-a-native-admission-policy.md) | KEDA's operator is fenced by a native admission policy: only its own APIService's and webhook's CA, and no Jobs | accepted |
| [0106](0106-autoscaled-websocket-services-surge-every-pod-at-once.md) | An autoscaled WebSocket service rolls out every new pod at once (maxSurge 100%) | accepted |
| [0107](0107-autoscaled-services-run-their-minimum-until-keda-is-served.md) | An autoscaled service runs its minimum of its own until the cluster serves KEDA's kind | accepted |
| [0108](0108-prod-enforces-networkpolicies-with-the-vpc-cni.md) | Prod enforces NetworkPolicies with the VPC CNI's own network policy agent, in standard mode | accepted |
| [0109](0109-teardown-role-scoped-by-name-in-iam-and-by-tag-for-the-network.md) | The teardown role removes IAM only by the environment's name and tag, and the VPC, subnets and internet gateway only when they're tagged | accepted |
| [0110](0110-alert-destinations-in-ssm-and-a-heartbeat-for-watchdog.md) | Prod's alerts reach a person: the Slack webhook and a heartbeat check live in SSM for External Secrets, and Watchdog pings the heartbeat | accepted |
| [0112](0112-keda-metrics-server-runs-two-pods.md) | KEDA's metrics server runs two pods, spread over nodes, with a PodDisruptionBudget that keeps one | accepted |
| [0113](0113-alerts-wait-for-traffic-and-for-a-new-deployment.md) | The SLO's burn alerts wait for 300 answers in their long window, and the readiness pages wait until a Deployment is 10 minutes old | accepted |
| [0114](0114-agent-spend-capped-at-10-dollars-with-a-live-off-switch.md) | Agents' model spend is capped at $10 a month by default, `LLM_ENABLED=false` stops a run in progress within 30 s, and a session without a result is charged its whole cap | accepted |
| [0115](0115-the-agents-sandbox-reopens-only-the-pinned-tools.md) | The agents' sandbox re-opens, read-only, only the pinned tools' install folders (it hides the whole home directory), and an empty alternates file is the sandbox's own guard | accepted; only a tool's version folder re-opened superseded by 0116 |
| [0116](0116-what-make-check-needs-inside-an-agents-sandbox.md) | What `make check` needs inside an agent's sandbox: proxy credentials up front, whole tool folders and tflint's plugins re-opened, and a read-only end-of-file check for `.claude/` | accepted; that `tflint` passes in a session superseded by 0117 |
| [0117](0117-tflint-fails-in-an-agents-session-and-ci-runs-it.md) | `tflint` fails in an agent's session, stays on, and CI's run of it is the one that counts | accepted |
| [0118](0118-prod-starts-its-own-nightly-teardown.md) | Prod starts its own nightly teardown: a CronJob in the cluster runs teardown.yml through a GitHub App, and GitHub's schedule stays as a second trigger | accepted |
| [0119](0119-browser-tests-play-the-whole-stack-on-incredibuild-linux.md) | The browser tests (Playwright) play the whole local stack as two players on Chromium, Firefox and WebKit, and on Linux they run on Incredibuild | accepted |
| [0120](0120-browser-tests-on-windows-and-macos-play-a-fake-game.md) | On Windows and macOS the browser tests play a fake game server (`tests/fake-game`), Linux plays both as the drift check, Windows runs on Incredibuild and macOS on `main` only | accepted; its report on `main` replaced by 0132 |
| [0121](0121-the-last-rounds-results-get-their-pause-before-the-end.md) | The last round gets a results phase like every other round, and the game ends when that pause ends | accepted |
| [0122](0122-the-game-hands-back-the-answer-a-player-locked-in.md) | The game hands back the answer a player locked in: `answer:submit`'s acknowledgement carries it as stored, and `room:resume` and `room:sync` replies carry `myAnswer` | accepted |
| [0123](0123-a-new-game-with-the-same-players.md) | A new game with the same players, from the final ranking: the first to ask opens a private room and hosts it, the others join it, and the ended room records it by compare-and-set | accepted; a game with bots brings its bots along since 0127 |
| [0124](0124-argo-cd-keeps-the-certificate-a-chart-makes-at-render-time.md) | Argo CD keeps the certificate a chart makes at render time: an add-on lists those fields under `ignoreDifferences`, every add-on syncs with `RespectIgnoreDifferences`, and `make deploy` requires it for generated webhook CAs and TLS keys | accepted |
| [0125](0125-the-game-on-its-own-domain-over-https.md) | The game on its own domain over HTTPS, from one value: a Route 53 zone and ACM certificate in _global, the domain on the cluster once its certificate is issued, the Ingresses on 443 with a redirect and HSTS, and env.sh pointing the record at each new ALB | accepted |
| [0126](0126-axe-checks-every-screen-in-the-browser-tests.md) | axe-core checks every screen of a game in the browser tests, against WCAG 2 A and AA; any violation fails | accepted |
| [0127](0127-quick-play-against-bots.md) | Quick play against bots: a waiting player fills the room's empty seats with scripted bots; their answers are list words from the validator's `POST /v1/words`, decided at each round's start and stored with the round in Redis; bots never vote, hold no token and stay out of the answers stream | accepted |
| [0128](0128-limits-between-the-game-and-the-validator.md) | Limits between the game and the validator: each game pod caps its calls in flight and queued, retries connection errors and 502/503/504 with `Retry-After` and full jitter inside a time budget, and stops calling while a circuit breaker is open; each validator replica serves `VALIDATOR_MAX_IN_FLIGHT` requests at once and sheds the rest with 503 and `Retry-After` | accepted |
| [0129](0129-the-word-filter-matches-normalized-letter-runs.md) | The word filter matches normalized letter runs from a reviewed list (`apps/game/src/filter/blocklist.json`), read as written, without vav and yod, and as Latin keys typed for Hebrew, with an allowlist for innocent words that hold a term | accepted |
| [0130](0130-per-address-limits-in-redis-and-a-redis-that-refuses-writes-when-full.md) | Per-address limits on connection attempts, seats and rooms, counted in Redis in fixed windows so every game pod shares them; Redis keeps `noeviction` under a cap everywhere, with an alert at 70 %; `make deploy` keeps the game's Ingress to its Socket.IO path | accepted |
| [0131](0131-leaving-a-game-in-progress.md) | Leaving a game in progress gives the seat up for good: its token is dropped, the leaver keeps their points but ranks last and can't win, nothing waits on them, the host role moves on, and a room with no person left ends at once | accepted |
| [0132](0132-one-report-for-any-red-check-on-main.md) | One issue for any red check on `main`, `ci: a check failed on main`, commented on while open; a macOS leg GitHub dropped without a runner doesn't fail `main`'s `ci-ok` | accepted |
| [0133](0133-integration-tests-fail-in-ci-without-their-service.md) | Integration suites fail when their service's URL is missing in CI or under a `make *-integration` target, and skip with a banner anywhere else; deadline tests move the deadline by Redis's clock instead of sleeping until it | accepted |
| [0134](0134-report-a-player-to-the-log-and-mute-in-your-own-view.md) | Report a player to the game's log and mute a player in your own view: `player:report` writes one fixed-field log line (both players' ids and nicknames, the reported answer) and counts it, once per pair in a room, with a per-address limit in Redis; mute stays in the browser, for the room | accepted |
| [0135](0135-an-alert-when-prod-is-still-up-in-the-morning.md) | An alert when prod is still up in the morning: a PrometheusRule fires between 05:00 and 09:00 UTC on a cluster with EC2 nodes that is more than 6 hours old, as a ticket to Slack; it can't read `KEEP_ALIVE_UNTIL`, so it informs | accepted |
| [0136](0136-the-web-ui-strings-in-one-locale-map.md) | The web UI's strings in one locale map: a file per language under `apps/web/src/locales/`, keyed by id, with its `lang` and `dir`; the page shell is filled from it at build; a unit test fails on a Hebrew letter anywhere else in `src/` | accepted |
| [0137](0137-open-data-words-come-from-a-script-and-a-reviewed-exclusion-list.md) | Open-data words come from a committed script (`data/tools/wikidata_seed.py`) and a reviewed exclusion list (`data/tools/wikidata_exclude.json`), as a last list per category of the words no other list has; a category joins once its output is reviewed (country and city first) | accepted; the endpoint, the word limit and the order in which words go in made per category by 0142 |
| [0138](0138-a-unit-test-coverage-floor-per-app.md) | Each app's unit tests keep their coverage at or above a floor in `ci/coverage-floors.json` (line coverage of `src/` from vitest, statement coverage from `go test`), checked by `ci/coverage-floor.sh` in `make game`, `bots`, `web` and `validator`; the floors start half a point below today, rounded down, and rise by hand | accepted |
| [0139](0139-the-game-and-validator-logs-in-loki-sent-by-alloy.md) | The game's and the validator's logs in Loki in the cluster, kept 24 hours on a volume deleted with the cluster, sent by Alloy through the Kubernetes API with one Role in `rarebit`; no authentication on Loki, a NetworkPolicy lets only Alloy, Grafana and Prometheus in; Grafana queries it; the privacy notice says so | accepted |
| [0140](0140-a-synthetic-canary-in-the-cluster.md) | A synthetic canary in the cluster: the bots image's `canary` mode as a service (`deploy/apps/canary`) plays one marked private game after another against the game's Service and serves its verdicts on `/metrics`; its handshake's `synthetic` mark keeps its games out of the answers stream, the players' counters, the active rooms, the SLO and quick play; four alerts, silent while Argo CD's controller is at 0 (a teardown) | accepted |
| [0141](0141-anonymous-product-counters-and-a-product-dashboard.md) | Anonymous product counters in the game, games started and ended (completed, ended early, abandoned), rounds finished and seats given up by round, labelled only by mode, canary, round and outcome; a "Product" Grafana dashboard with completion and drop-off per round; a canary's games count under `canary="true"` | accepted |
| [0142](0142-open-data-words-grow-by-popularity-under-a-per-letter-cap.md) | Open-data words grow by popularity under a per-letter cap: each category names its endpoint (the Wikidata Query Service, or QLever over the same data for taxon walks and big queries), words go in most-linked first, at most 300 per category and starting letter (hand words included), a vav/yod spelling variant of a kept word is dropped; animal and plant join | accepted |
| [0143](0143-rarebit-is-a-demo.md) | Rarebit is a demo, not an always-on product: prod runs while someone works on it or shows it (`plat env up`, the nightly teardown, `KEEP_ALIVE_UNTIL`), so a shared link is usually down; the README says so, and the UI doesn't change. A product would need an environment that stays up and Redis persistence (#30), roughly $15–30 a month by an outside estimate, not priced | accepted |
| [0144](0144-quick-play-votes-count-once-per-address.md) | Quick-play votes count once per address: in a public room the `VOTE` script counts the last vote from each client address and none from the address of the answer's author, using a hash of each seat's address salted per room (never the address), kept with the room; private rooms count every vote | accepted |
| [0145](0145-the-game-s-own-hebrew-keys-for-answers-on-a-touchscreen.md) | The game's own Hebrew keys for answers on a touchscreen: during a round on `(pointer: coarse)`, the Israeli layout at the bottom of the screen and `inputmode="none"` on the real answer field, the round's sheet fixed to the visual viewport above them; a switch to the phone's own keyboard, remembered in `localStorage`; the field asks any phone keyboard for Hebrew, no corrections and a send key | accepted |
| [0146](0146-a-scan-exception-is-one-cve-with-an-expiry.md) | A scan exception is one CVE with an expiry: a line in `.trivyignore` (owned by the platform owner) with an `exp:` date at most two weeks out, its reason (why no pinnable base has the fix, why it isn't reachable in the images) and a tracking issue, only when no base we can pin has the fix; the first is CVE-2026-136270 in glibc, until 2026-12-23 (#384) | accepted |
| [0147](0147-a-page-that-meets-a-version-mix-reloads-itself.md) | A page that meets a version mix during a rollout reloads itself: `recover.js`, a plain script with a fixed name revalidated on every load, runs first and, when one of the page's hashed files fails while it loads, shows a Hebrew notice and reloads after 1, 2, 4, 8, then 15 s for up to 3 minutes, then offers a button; once the page has loaded it never reloads by itself, only offers the button; the seat comes back by its token; a missing asset's 404 is `no-store`; the ALB's stickiness stays | accepted |
| [0148](0148-answer-events-are-written-with-the-round-s-result.md) | Answer events are written with the round's result: the room's compare-and-set script appends the round's entries to `rb:answers` in the same step, so a pod or connection failure can't separate them; each entry starts with `answer_id` (`<room>:<round>:<player>`), unique per answer, for ingest to upsert on; a stream that refuses an entry is counted, and the round goes on | accepted |
