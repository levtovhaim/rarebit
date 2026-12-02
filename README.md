# Rarebit

A real-time multiplayer word game in the style of Eretz Ir (ארץ עיר), played from phones, and the internal developer platform it runs on.

Each round shows a Hebrew letter and a category, and every player has 20 seconds to answer. The rarer your valid answer, the more points it scores. Players join a private room with a code, or use public quick play.

## Status

Early setup: the game runs locally, web UI included (`make up`, below, then play at http://127.0.0.1:8080); no platform yet. In place so far: the contributor rules, shared tooling for agents and reviewers, the CI runner evaluation ([results](docs/benchmarks/ci-runners.md)) and the runner policy that came out of it, with its kill switch (`ci/runner-policy.yaml`, ADR 0005, [runbook](docs/runbooks/ci-runner-fallback.md)), the pull request checks: `make check` on every change, each other check when the change touches its paths, and `ci-ok` to sum them up (`.github/workflows/ci.yml`, ADRs 0043 and 0044, [runbook](docs/runbooks/ci-checks.md)), the one Helm chart every service deploys with, checked by `make deploy` (`deploy/charts/service`, ADR 0045), permission guardrails for agent sessions (ADRs [0006](docs/adr/0006-agent-permission-gate.md) and [0007](docs/adr/0007-infra-changes-by-human-approval.md)), the C++ Hebrew normalization library ([native/hebrew-normalize](native/hebrew-normalize/README.md), `make native`), word lists for sixteen categories: the six regular ones and ten more, such as famous people, movies, brands and surnames ([data/](data/README.md)), the Go validator that checks answers against them in Postgres, with its container image ([apps/validator](apps/validator/README.md), `make validator`, `make validator-image-smoke`), the game server, which keeps every room in Redis so any pod can serve it, with its container image ([apps/game](apps/game/README.md), `make game`, `make game-image-smoke`), the bots that play it: the synthetic game, load tests and the chaos observer ([apps/bots](apps/bots/README.md), `make bots`), the local stack that runs them all ([compose/](compose/README.md)), the web UI for phones, in Hebrew, with its nginx image ([apps/web](apps/web/README.md), `make web`, `make web-image-smoke`), and `rarebit-cli`, which checks answers offline with the validator's rules and runs the bots ([native/rarebit-cli](native/rarebit-cli/README.md), `make native`), and the first infrastructure: Terraform modules for the state bucket, the image registries (main and PR repositories per service, ADR 0036), the OIDC roles CI will use to reach AWS without stored keys (ADR 0038) and the cost budgets and anomaly alerts (ADR 0041), and the Terragrunt layer that applies them ([infra/](infra/README.md), `make infra`; all four exist, and the bucket holds its own state); and prod's VPC and EKS cluster, created for a work session and destroyed at its end, one command each way (`bash platform/env.sh up` / `down`, [runbook](docs/runbooks/eks.md)), deployed by Argo CD from git like the local kind cluster, with Karpenter's spot nodes, secrets from SSM through External Secrets, Postgres backed up to S3 and restored on the next `up`, and a nightly teardown unless `KEEP_ALIVE_UNTIL` keeps it up. What exists and what's planned: [docs/architecture.md](docs/architecture.md). The CI golden path, the Kubernetes platform and the rest of the infrastructure arrive in small pull requests.

## What it will include

- **Game services:** a React web UI (Hebrew, RTL), a Node.js + Socket.IO game server that keeps all room state in Redis, a Go validator backed by a C++ Hebrew normalization library, and simulated players for load and end-to-end tests.
- **A platform around them:** golden-path templates, one shared Helm chart, reusable GitHub Actions workflows, GitOps with Argo CD, a preview environment per pull request, policy guardrails, observability with SLOs, and cost controls.
- **Built for many parallel contributors, human or AI agent:** CI scoped to what changed, a merge queue, isolated previews and least-privilege identities.

## Set up a machine

1. On Windows, work inside WSL (Ubuntu): the tools, scripts and hooks assume a Linux shell ([ADR 0003](docs/adr/0003-tool-versions-with-mise.md)). Install [mise](https://mise.jdx.dev), then run `mise install` in the repo root. It installs the pinned tool versions from `.mise.toml` (Terraform, Terragrunt, kubectl, Helm, kind, linters and scanners, language runtimes, CMake and Ninja), and inside this directory it sets `AWS_PROFILE=rarebit`. The C/C++ compiler for `make native` and `make validator` comes from the OS (on Ubuntu: `sudo apt install build-essential`), the integration targets (`make *-integration`) need Docker, and the image targets (`make *-image`, `make *-image-smoke`, and `make up`, which builds the images) need Docker with BuildKit (the default since Docker 23) and curl.
2. Sign in to GitHub: `gh auth login`.
3. Maintainers with AWS access only: `aws login --profile rarebit`. It gives short-lived credentials from a console sign-in, so no access keys are stored. To run Terragrunt, also set `RAREBIT_AWS_ACCOUNT_ID` in a git-ignored `.mise.local.toml` ([infra/README.md](infra/README.md) → Setup).

## Run it locally

With Docker running:

```bash
make up      # Postgres, the validator, Redis, two game servers and the web UI behind nginx: play at http://127.0.0.1:8080
make smoke   # three bots play a full game through it
make down    # removes it all
```

What runs and how: [compose/README.md](compose/README.md).

The same services on local Kubernetes, deployed by Argo CD from your branch on GitHub (push it first):

```bash
make kind-up     # a kind cluster, images built from your checkout, Argo CD, then everything from git: play at http://127.0.0.1:8090
make kind-smoke  # three bots play a full game through it
make kind-down   # deletes the cluster and its registry
```

How it works: ADRs [0051](docs/adr/0051-argo-cd-deploys-each-environment-from-git.md) and [0052](docs/adr/0052-local-kubernetes-on-kind.md), and [docs/runbooks/kind.md](docs/runbooks/kind.md).

The kind cluster also runs:
- **Prometheus and Grafana,** with the "Game overview" dashboard (ADRs [0053](docs/adr/0053-metrics-with-kube-prometheus-stack.md) and [0055](docs/adr/0055-servicemonitors-from-the-shared-chart-and-dashboards-in-git.md));
- **Kyverno,** auditing the app namespace against the golden path's rules ([ADR 0054](docs/adr/0054-policies-as-code-with-kyverno-audit-first.md));
- **a preview per pull request,** at `http://pr-<number>.preview.localhost:8090`, from the images CI built for it, once the previews GitHub App's key is set in `.mise.local.toml` and `aws login` is current ([runbook](docs/runbooks/previews.md), ADRs [0080](docs/adr/0080-a-hostname-per-preview.md)–[0085](docs/adr/0085-kind-pulls-pr-images-through-an-ecr-mirror.md));
- **Alertmanager and the alerts,** each linked to its runbook; in prod it posts to Slack, and pings a heartbeat check that emails when the alerting path goes quiet, once you've put both URLs in SSM ([runbook](docs/runbooks/alerts.md), ADRs [0100](docs/adr/0100-alerts-from-git-with-alertmanager-and-a-burn-rate-slo.md) and [0110](docs/adr/0110-alert-destinations-in-ssm-and-a-heartbeat-for-watchdog.md));
- **KEDA,** scaling the game on its players per pod ([runbook](docs/runbooks/autoscaling.md), [ADR 0101](docs/adr/0101-the-game-scales-on-players-with-keda.md)).

The runbook says how to open each. After each main build, CI opens a pull request that promotes the new images to prod by digest, and it merges itself once its checks pass ([ADR 0084](docs/adr/0084-promotion-pull-requests-from-a-github-app.md)).

## Add a service

```bash
cd platform/cli
uv run plat new-service <name> --repositories-only    # a pull request: its image repositories, applied from main
uv run plat new-service <name> --description "What it does, in one sentence." --owner <github-login> --tier 3
```

The second writes a Go HTTP service with the runtime contract, its image and tests, its chart values, catalog entry and runbook, and puts it in CI, the Makefile and the previews. From there it takes the path every change takes: checks, a preview, the merge, and the promotion to prod ([runbook](docs/runbooks/new-service.md), [ADR 0102](docs/adr/0102-new-services-from-one-template-found-by-their-folders.md)).

## Contributing

Read [CLAUDE.md](CLAUDE.md) first. It holds the rules every contributor follows, the architecture and the documentation map. Every change goes through a pull request. Run `make check` before every commit. Changes to platform paths (CI and the runner policy, infrastructure, GitOps including per-environment values, the `plat` CLI and policies, ADRs, quality gates, tool and scanner config, agent rules and the service catalog) request a review from their code owners ([CODEOWNERS](.github/CODEOWNERS)). Decisions are recorded as ADRs in `docs/adr/`.

## License

[MIT](LICENSE)
