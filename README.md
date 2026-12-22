# Rarebit

A real-time multiplayer word game in the style of Eretz Ir (ארץ עיר), played from phones, and the internal developer platform it runs on. Players know the game as **tiktakot** (טיק טאק אות); Rarebit is its name in the code and on the platform.

Each round shows a Hebrew letter and a category, and every player has 20 seconds to answer. The rarer your valid answer, the more points it scores, and when a game ends, one tap starts a new one with the same players. The platform around it is built so many contributors, people or AI agents, can ship in parallel safely.

**It's a demo, not an always-on service** ([ADR 0143](docs/adr/0143-rarebit-is-a-demo.md)): prod runs only while someone is working on it or showing it, and a nightly teardown takes it down otherwise, so a link to the game is usually down: the domain then shows a standby page that says the game will be back ([ADR 0161](docs/adr/0161-a-standby-page-on-the-domain-while-prod-is-down.md)).

![Prod at runtime: EKS, Argo CD, Karpenter, External Secrets, Postgres with S3 backups, Kyverno, Prometheus, Alertmanager and KEDA](docs/diagrams/runtime.svg)

**New here?** [The tour](docs/tour/README.md) explains each part in a short page, with its decisions, failure modes and measured numbers.

## What's inside

| Area | In one line | Read |
|---|---|---|
| CI golden path | Every pull request runs `make check` and the checks its paths need, summed up in one required check, `ci-ok` | [tour](docs/tour/01-ci-golden-path.md) |
| CI runners | Each job's runner comes from one policy file. Every job runs on GitHub-hosted runners; until December 2026 the longest ones ran on [a second fleet](docs/legacy/incredibuild-runners.md) | [tour](docs/tour/02-ci-runners.md) |
| Infrastructure as code | Plain Terraform modules, a thin Terragrunt layer, state in S3, AWS reached through OIDC with no stored keys | [tour](docs/tour/03-infrastructure-as-code.md) |
| Runtime on EKS | Prod comes up and goes down with one command; Karpenter nodes, secrets from SSM, Postgres restored from S3 on every `up` | [tour](docs/tour/04-runtime-on-eks.md) |
| GitOps, promotion and previews | Argo CD deploys from git; a GitHub App promotes each main build by digest; a preview per labeled pull request | [tour](docs/tour/05-gitops-promotion-previews.md) |
| Observability, alerts and autoscaling | Prometheus, Grafana, the game's and the validator's logs in Loki for a day, alerts tested offline with a burn-rate SLO, KEDA scaling the game on its players | [tour](docs/tour/06-observability-alerts-autoscaling.md) |
| Security and policy | Least-privilege roles, Kyverno policies, enforced NetworkPolicies, pinned everything | [tour](docs/tour/07-security-and-policy.md) |
| Cost controls | Up only while used, a nightly teardown, budgets and anomaly alerts, a NAT instance instead of a NAT Gateway | [tour](docs/tour/08-cost-controls.md) |
| Many agents in parallel | Headless agents in sandboxes, one issue each, no GitHub credential, a spend cap and a live off switch | [tour](docs/tour/09-many-agents.md) |
| Developer experience | `plat`, mise, make and a local Kubernetes cluster that deploys like prod | [tour](docs/tour/10-developer-experience.md) |

## How a change ships

```mermaid
flowchart TB
    subgraph pr ["On the pull request"]
        direction LR
        PR["pull request"] --> PICK["ci.yml picks the<br/>checks for its paths"]
        PICK --> RUN["each job on the runner<br/>the policy names"]
        RUN --> OK{"ci-ok"}
        OK -- "label preview" --> PREV["its own preview<br/>(namespace pr-n)"]
    end
    subgraph main ["After the merge"]
        direction LR
        MERGE["squash merge<br/>to main"] --> BUILD["main build:<br/>images to ECR"]
        BUILD --> PROMO["promotion PR by a GitHub App,<br/>images pinned by digest"]
        PROMO -- "ci-ok, auto-merge" --> ARGO["Argo CD syncs<br/>from git"]
        ARGO --> PROD["prod"]
    end
    pr -- "ci-ok green" --> main
```

The end-to-end picture, with the runners and the agents: [docs/diagrams/ci-end-to-end.svg](docs/diagrams/ci-end-to-end.svg).

## Measured, not estimated

| What | Number | Source |
|---|---|---|
| Prod up, and down again | about 25 and 20 minutes | [EKS runbook](docs/runbooks/eks.md) |
| Incredibuild (until 2026-12-22) against GitHub-hosted, same compile | 2.7× faster on Linux (8 vCPUs against 4), 1.9× on Windows (4 against 4) | [runner findings](docs/benchmarks/ci-runner-findings.md) |
| Waiting for a runner | 2–3 seconds on GitHub-hosted; on Incredibuild, 13 seconds in the median and 6.6 minutes at p95 on Linux, over 11 days | [runner findings](docs/benchmarks/ci-runner-findings.md), [ADR 0167](docs/adr/0167-ci-queue-time-check-per-runner-label.md) |
| The `validator` check, queue and run, median | 125 s on GitHub-hosted, 54 s on Incredibuild on an ordinary day | [moved checks](docs/benchmarks/moved-checks.md) |
| The browser tests on the whole stack, queue and run, median | 426 s on GitHub-hosted, 249 s on Incredibuild on an ordinary day | [moved checks](docs/benchmarks/moved-checks.md) |
| Ten pull requests at once, to the last `ci-ok` | 6.0 min on GitHub-hosted, 8.0 on Incredibuild | [agent bursts](docs/benchmarks/parallel-agents.md) |
| 600 players on EKS | 6 ready game pods in 90 s; answers acknowledged at p95 in about 4.8 ms, against an SLO of 250 ms | [load test](docs/benchmarks/game-load.md) |

## Set up a machine

1. On Windows, work inside WSL (Ubuntu): the tools, scripts and hooks assume a Linux shell ([ADR 0003](docs/adr/0003-tool-versions-with-mise.md)). Install [mise](https://mise.jdx.dev), then run `mise install` in the repo root. It installs the pinned tool versions from `.mise.toml`, and inside this directory it sets `AWS_PROFILE=rarebit`. The C/C++ compiler for `make native` and `make validator` comes from the OS (on Ubuntu: `sudo apt install build-essential`); the integration and image targets need Docker with BuildKit, and curl.
2. Sign in to GitHub: `gh auth login`.
3. Maintainers with AWS access only: `aws login --profile rarebit`, which gives short-lived credentials from a console sign-in, so no access keys are stored. To run Terragrunt, also set `RAREBIT_AWS_ACCOUNT_ID` in a git-ignored `.mise.local.toml` ([infra/README.md](infra/README.md) → Setup).

## Run it locally

With Docker running:

```bash
make up      # Postgres, the validator, Redis, two game servers and the web UI behind nginx: play at http://127.0.0.1:8080
make smoke   # three bots play a full game through it
make down    # removes it all
```

The browser tests play the same stack as two people would, in Chromium, Firefox and WebKit at phone size, and check every screen of a game for accessibility with axe-core ([runbook](docs/runbooks/e2e.md)). Start it with short games for them:

```bash
RAREBIT_ROUND_SECONDS=5 RAREBIT_MAX_ROUNDS=2 make up e2e
make down
```

Without Docker, `make e2e-fake` plays the same tests against a fake game server ([tests/fake-game](tests/fake-game/README.md)); CI runs it on Linux and Windows, and on macOS on `main`.

The same services on local Kubernetes, deployed by Argo CD from your branch on GitHub (push it first):

```bash
make kind-up     # a kind cluster, images built from your checkout, Argo CD, then everything from git: play at http://127.0.0.1:8090
make kind-smoke  # three bots play a full game through it
make kind-down   # deletes the cluster and its registry
```

kind also runs Prometheus and Grafana, Loki with the game's and the validator's logs, Kyverno, Alertmanager with the alerts, KEDA, and a preview per labeled pull request ([runbook](docs/runbooks/kind.md)).

## Prod

A person brings prod up for a work session and takes it down at the end, one command each way ([runbook](docs/runbooks/eks.md)):

```bash
cd platform/cli
uv run plat env up --yes     # network, cluster and Argo CD; Argo CD deploys the rest from git
uv run plat env down --yes   # Postgres's last backup, the services and the load balancer, the nodes, then Terraform
```

A nightly CI job also takes it down unless `KEEP_ALIVE_UNTIL` says otherwise ([ADR 0075](docs/adr/0075-nightly-teardown-from-ci.md)). Prod starts that job itself every night, from a CronJob in the cluster, because GitHub's own schedule skips most nights ([ADR 0118](docs/adr/0118-prod-starts-its-own-nightly-teardown.md)).

## Add a service

```bash
cd platform/cli
uv run plat new-service <name> --repositories-only    # a pull request: its image repositories, applied from main
uv run plat new-service <name> --description "What it does, in one sentence." --owner <github-login> --tier 3
```

The second writes a Go HTTP service with the runtime contract, its image and tests, its chart values, catalog entry and runbook, and puts it in CI, the Makefile and the previews ([runbook](docs/runbooks/new-service.md), [ADR 0102](docs/adr/0102-new-services-from-one-template-found-by-their-folders.md)).

## Where things are

| Path | What |
|---|---|
| `apps/` | the game server, the validator, the web UI, the bots and the ingest worker that stores answers for rarity |
| `native/` | the C++ Hebrew normalization library and `rarebit-cli` |
| `data/` | word lists and categories, changed only by pull request |
| `infra/` | Terraform modules and the Terragrunt live layer |
| `deploy/` | the shared Helm chart, Argo CD's applications, per-environment values, previews, kind |
| `platform/` | `plat`, the platform's command line, and `env.sh` |
| `ci/`, `.github/workflows/` | the checks, the runner policy and the reusable workflows |
| `docs/` | [tour](docs/tour/README.md), [architecture](docs/architecture.md), [decisions](docs/adr/README.md), [runbooks](docs/runbooks/), [postmortems](docs/postmortems/), [benchmarks](docs/benchmarks/), [cost](docs/cost.md), [diagrams](docs/diagrams/), [legacy](docs/legacy/incredibuild-runners.md) (CI's second fleet, until December 2026) |

## Contributing

Read [CLAUDE.md](CLAUDE.md) first. It holds the rules every contributor follows, the architecture and the documentation map. Every change goes through a pull request. Run `make check` before every commit. Changes to platform paths (CI and the runner policy, infrastructure, GitOps including per-environment values, the `plat` CLI and policies, ADRs, quality gates, tool and scanner config, agent rules and the service catalog) request a review from their code owners ([CODEOWNERS](.github/CODEOWNERS)). Decisions are recorded as ADRs in `docs/adr/`.

## License

[MIT](LICENSE)
