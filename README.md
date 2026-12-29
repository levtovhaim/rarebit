# Rarebit

A real-time multiplayer word game in the style of Eretz Ir (ארץ עיר), played from phones, and the internal developer platform it runs on. Players know the game as **tiktakot** (טיק טאק אות); Rarebit is its name in the code and on the platform.

Each round shows a Hebrew letter and a category, and every player has 20 seconds to answer. The rarer your valid answer, the more points it scores, and when a game ends, one tap starts a new one with the same players. The platform around it is built so many contributors, people or AI agents, can ship in parallel safely.

**Play it: <https://tiktakot.app>.** It runs all the time on one rented server with k3s, set up by one script and deployed by Argo CD from this repository ([ADR 0187](docs/adr/0187-an-always-on-environment-on-one-rented-server.md)). It's still a demo: one machine, with nothing to take over when it's down.

![Runtime: one server with k3s, Traefik, the game's services, Postgres, Redis, Argo CD, Prometheus, Loki and Kyverno](docs/diagrams/runtime.svg)

Until 2026-12-23 it ran on AWS, a session at a time: [how it used to run](#how-it-used-to-run).

**New here?** [The tour](docs/tour/README.md) explains each part in a short page, with its decisions, failure modes and measured numbers.

## What's inside

| Area | In one line | Read |
|---|---|---|
| CI golden path | Every pull request runs `make check` and the checks its paths need, summed up in one required check, `ci-ok` | [tour](docs/tour/01-ci-golden-path.md) |
| CI runners | Each job's runner comes from one policy file. Every job runs on GitHub-hosted runners; until December 2026 the longest ones ran on [a second fleet](docs/legacy/incredibuild-runners.md) | [tour](docs/tour/02-ci-runners.md) |
| Infrastructure as code | The AWS side, on demand: plain Terraform modules, a thin Terragrunt layer, state in S3, AWS reached through OIDC with no stored keys | [tour](docs/tour/03-infrastructure-as-code.md) |
| Runtime | One server with k3s: a firewall in front of Kubernetes, Traefik with a Let's Encrypt certificate, Postgres and Redis in the cluster | [tour](docs/tour/04-runtime.md) |
| GitOps, promotion and previews | Argo CD deploys from git; a GitHub App promotes each main build by digest; a preview per labeled pull request | [tour](docs/tour/05-gitops-promotion-previews.md) |
| Observability, alerts and autoscaling | Prometheus, Grafana, the game's and the validator's logs in Loki for a day, alerts tested offline with a burn-rate SLO; on clusters with more than one node, KEDA scales the game on its players | [tour](docs/tour/06-observability-alerts-autoscaling.md) |
| Security and policy | Least-privilege roles, Kyverno policies, enforced NetworkPolicies, pinned everything | [tour](docs/tour/07-security-and-policy.md) |
| Cost controls | A fixed price for the server, and AWS at $0 while it's off and emptied; for a session there, a nightly teardown, budgets and anomaly alerts | [tour](docs/tour/08-cost-controls.md) |
| Many agents in parallel | Headless agents in sandboxes, one issue each, no GitHub credential, a spend cap and a live off switch | [tour](docs/tour/09-many-agents.md) |
| Developer experience | `plat`, mise, make and a local Kubernetes cluster that deploys like the server | [tour](docs/tour/10-developer-experience.md) |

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
        MERGE["squash merge<br/>to main"] --> BUILD["main build:<br/>images to GHCR"]
        BUILD --> PROMO["promotion PR by a GitHub App,<br/>images pinned by digest"]
        PROMO -- "ci-ok, auto-merge" --> ARGO["Argo CD syncs<br/>from git"]
        ARGO --> PROD["the server"]
    end
    pr -- "ci-ok green" --> main
```

The end-to-end picture, with the runners and the agents: [docs/diagrams/ci-end-to-end.svg](docs/diagrams/ci-end-to-end.svg).

## Measured, not estimated

| What | Number | Source |
|---|---|---|
| On the server: 12 games at once, played by 36 bots | all finished; answers acknowledged at p95 in 85 ms from a home connection, network included, and in under 5 ms at p99 on the server itself | [load test](docs/benchmarks/game-load.md#on-the-server-2026-12-23) |
| On AWS: the whole environment up, and down again | about 25 and 20 minutes | [EKS runbook](docs/runbooks/eks.md) |
| On AWS: 600 players | 6 ready game pods in 90 s; answers acknowledged at p95 in about 4.8 ms, measured inside the cluster, against an SLO of 250 ms | [load test](docs/benchmarks/game-load.md) |
| Incredibuild (until 2026-12-22) against GitHub-hosted, same compile | 2.7× faster on Linux (8 vCPUs against 4), 1.9× on Windows (4 against 4) | [runner findings](docs/benchmarks/ci-runner-findings.md) |
| Waiting for a runner | 2–3 seconds on GitHub-hosted; on Incredibuild, 13 seconds in the median and 6.6 minutes at p95 on Linux, over 11 days | [runner findings](docs/benchmarks/ci-runner-findings.md), [ADR 0167](docs/adr/0167-ci-queue-time-check-per-runner-label.md) |
| The `validator` check, queue and run, median | 125 s on GitHub-hosted, 54 s on Incredibuild on an ordinary day | [moved checks](docs/benchmarks/moved-checks.md) |
| The browser tests on the whole stack, queue and run, median | 426 s on GitHub-hosted, 249 s on Incredibuild on an ordinary day | [moved checks](docs/benchmarks/moved-checks.md) |
| Ten pull requests at once, to the last `ci-ok` | 6.0 min on GitHub-hosted, 8.0 on Incredibuild | [agent bursts](docs/benchmarks/parallel-agents.md) |

## Set up a machine

1. On Windows, work inside WSL (Ubuntu): the tools, scripts and hooks assume a Linux shell ([ADR 0003](docs/adr/0003-tool-versions-with-mise.md)). Install [mise](https://mise.jdx.dev), then run `mise install` in the repo root. It installs the pinned tool versions from `.mise.toml`, and inside this directory it sets `AWS_PROFILE=rarebit`. The C/C++ compiler for `make native` and `make validator` comes from the OS (on Ubuntu: `sudo apt install build-essential`); the integration and image targets need Docker with BuildKit, and curl.
2. Sign in to GitHub: `gh auth login`.
3. Only for a session on AWS: `aws login --profile rarebit`, which gives short-lived credentials from a console sign-in, so no access keys are stored. To run Terragrunt, also set `RAREBIT_AWS_ACCOUNT_ID` in a git-ignored `.mise.local.toml` ([infra/README.md](infra/README.md) → Setup).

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

Without Docker, `make e2e-fake` plays the same tests against a fake game server ([tests/fake-game](tests/fake-game/README.md)); CI runs it on Linux and Windows, and on macOS twice a week.

The same services on local Kubernetes, deployed by Argo CD from your branch on GitHub (push it first):

```bash
make kind-up     # a kind cluster, images built from your checkout, Argo CD, then everything from git: play at http://127.0.0.1:8090
make kind-smoke  # three bots play a full game through it
make kind-down   # deletes the cluster and its registry
```

kind also runs Prometheus and Grafana, Loki with the game's and the validator's logs, Kyverno, Alertmanager with the alerts, KEDA, and a preview per labeled pull request ([runbook](docs/runbooks/kind.md)).

## The server

A merge to `main` is a deploy: Argo CD on the server follows this repository. What git can't hold is one script, run by a person over SSH ([runbook](docs/runbooks/server.md)):

```bash
bash platform/server.sh install   # the firewall and k3s on an empty Ubuntu server
bash platform/server.sh secrets   # asks for the alerts' addresses
bash platform/server.sh up        # Argo CD, which deploys the rest from git; ends with the page over HTTPS
bash platform/server.sh status    # read-only: the machine, the applications, the certificate
```

## How it used to run

From 2026-11-27 to 2026-12-23 the game ran on AWS EKS. It moved to one server to save money: EUR 8.49 a month plus VAT, against about $270 to $410 for a whole month of EKS. That's also why it was only ever up for a session at a time.

![How it used to run on AWS: EKS, Argo CD, Karpenter, External Secrets, Postgres with S3 backups, Kyverno, Prometheus, Alertmanager and KEDA](docs/legacy/diagrams/aws-eks/runtime.svg)

**All of it is still here, switched off, and CI tests it whenever a change touches it.** A person can start it whenever they want, next to the server, and tear it down again. [The runbook](docs/runbooks/aws-on-demand.md#go-back-to-aws) gets the account ready first; then:

```bash
gh variable set AWS_ENABLED --body true   # lets CI use AWS, the nightly teardown included
cd platform/cli
uv run plat env up      # network, cluster and Argo CD; shows the price per hour and asks first
uv run plat env down    # a last backup, the services, the nodes, then Terraform
```

- **[The game on AWS EKS](docs/legacy/aws-eks.md):** how it worked, what was good and what wasn't, and what's still in place.
- **[CI on Incredibuild's runners](docs/legacy/incredibuild-runners.md):** the second runner fleet that CI had until 2026-12-22, with its own diagrams.

## Add a service

```bash
cd platform/cli
uv run plat new-service <name> --description "What it does, in one sentence." --owner <github-login> --tier 3
```

It writes a Go HTTP service with the runtime contract, its image and tests, its chart values, catalog entry and runbook, and puts it in CI, the Makefile and the previews. The one step by hand: after CI's first push, make its image package public ([runbook](docs/runbooks/new-service.md), [ADR 0102](docs/adr/0102-new-services-from-one-template-found-by-their-folders.md)).

## Where things are

| Path | What |
|---|---|
| `apps/` | the game server, the validator, the web UI, the bots and the ingest worker that stores answers for rarity |
| `native/` | the C++ Hebrew normalization library and `rarebit-cli` |
| `data/` | word lists and categories, changed only by pull request |
| `infra/` | Terraform modules and the Terragrunt live layer, for AWS on demand |
| `deploy/` | the shared Helm chart, Argo CD's applications, per-environment values, previews, kind |
| `platform/` | `server.sh`, which sets up the server; `plat`, the platform's command line; and `env.sh`, for AWS |
| `ci/`, `.github/workflows/` | the checks, the runner policy and the reusable workflows |
| `docs/` | [tour](docs/tour/README.md), [architecture](docs/architecture.md), [decisions](docs/adr/README.md), [runbooks](docs/runbooks/), [postmortems](docs/postmortems/), [benchmarks](docs/benchmarks/), [cost](docs/cost.md), [what is kept about players](docs/data-record.md), [diagrams](docs/diagrams/), and legacy, until December 2026: [AWS EKS](docs/legacy/aws-eks.md), [CI's second fleet](docs/legacy/incredibuild-runners.md) |

## Contributing

Read [CLAUDE.md](CLAUDE.md) first. It holds the rules every contributor follows, the architecture and the documentation map. Every change goes through a pull request. Run `make check` before every commit. Changes to platform paths (CI and the runner policy, infrastructure, GitOps including per-environment values, the `plat` CLI and policies, ADRs, quality gates, tool and scanner config, agent rules and the service catalog) request a review from their code owners ([CODEOWNERS](.github/CODEOWNERS)). Decisions are recorded as ADRs in `docs/adr/`.

## License

[MIT](LICENSE)
