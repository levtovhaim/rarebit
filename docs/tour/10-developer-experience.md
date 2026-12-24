# Developer experience

The same pinned tools on a laptop and in CI, one command per task, and a local platform that costs nothing.

![How a change is delivered](../diagrams/delivery.svg)

## What it is

| Tool | What it does |
|---|---|
| [mise](../../.mise.toml) | Pins every tool, and [`mise.lock`](../../mise.lock) each download's checksum. `mise install` installs them. Inside the repository it also sets the AWS profile and region. |
| [make](../../Makefile) | One target per task. `make check` before every commit; each service has `make <name>` and an image smoke test. `make help` lists them. |
| [compose](../../compose/README.md) | `make up` runs the game at `http://127.0.0.1:8080`: Postgres, Redis, the validator, two game replicas and the web UI behind nginx. |
| [kind](../runbooks/kind.md) | `make kind-up` builds a local cluster where Argo CD deploys your pushed branch, with images built from your checkout: `http://127.0.0.1:8090`. |
| [`plat`](../../platform/cli) | The platform's command-line tool: `new-service`, `agents`, `bench`, and `status`, `doctor`, `env up` and `down` for AWS. |
| [`server.sh`](../runbooks/server.md) | The game's server, over SSH: `install`, `secrets`, `up`, and `status`, which only reads. |

A first run (on Windows, inside WSL):

```bash
mise install
make check
make up && make smoke              # bots play a full game
RAREBIT_ROUND_SECONDS=5 RAREBIT_MAX_ROUNDS=2 make up e2e   # two players, three browsers
make e2e-fake                      # the same tests against a fake game, no Docker
make kind-up && make kind-smoke    # the same game, deployed by Argo CD
(cd platform/cli && uv run plat doctor)
```

**A new service** takes one pull request ([runbook](../runbooks/new-service.md)). `plat new-service <name> …` writes a Go service from the template: the runtime contract, image and tests, chart values, catalog entry and runbook. It also wires it into CI, the Makefile and the previews. After CI's first push, an owner makes its image package public, once.

Images and deployed services are found by their folders ([`ci/services.sh`](../../ci/services.sh)). `plat` writes the few entries that remain, such as the new check in `ci.yml`.

## Why

| Decision | ADR |
|---|---|
| One file pins every tool | [0003](../adr/0003-tool-versions-with-mise.md) |
| CI installs the same pins | [0044](../adr/0044-ci-tools-from-mise-without-its-env.md) |
| A local stack with compose and nginx | [0024](../adr/0024-local-stack-with-compose-and-nginx.md) |
| One script brings prod on AWS up and down, and `plat env` calls it | [0049](../adr/0049-prod-up-and-down-as-one-script.md) |
| Local Kubernetes on kind | [0052](../adr/0052-local-kubernetes-on-kind.md) |
| Traefik reads only the namespaces it serves; a preview's route on kind is in `preview-routes` | [0166](../adr/0166-traefik-reads-only-the-namespaces-it-serves.md) |
| `plat` in Python with Typer, locked by uv | [0066](../adr/0066-plat-cli-in-python-with-typer-and-uv.md) |
| New services from one template, found by their folders | [0102](../adr/0102-new-services-from-one-template-found-by-their-folders.md) |

## How it fails

| Symptom | Runbook |
|---|---|
| `plat doctor` reports a failure before a bring-up | [eks: bring up](../runbooks/eks.md#bring-up) |
| `make kind-up` fails, or an application isn't Healthy | [kind: first five minutes](../runbooks/kind.md#diagnose-first-5-minutes) |
| `plat new-service` refuses, or the new service's jobs fail | [new-service: first five minutes](../runbooks/new-service.md#diagnose-first-5-minutes) |
| The local stack won't start, or port 8080 is taken | [compose: troubleshooting](../../compose/README.md#troubleshooting) |
| A tool download fails | [ci-checks: what it means](../runbooks/ci-checks.md#what-it-means) |

Known limits:
- kind is close to the server, not the same: both take players in through Traefik, but kind has no TLS and no firewall, and it runs KEDA, which the server doesn't. EKS differs more: a load balancer, node autoscaling, and secrets from External Secrets. Traefik routes only Ingresses in the two namespaces it reads, `rarebit` and `preview-routes`: one anywhere else answers 404 ([kind: first five minutes](../runbooks/kind.md#diagnose-first-5-minutes)).
- Whoever can push to the branch a kind cluster follows controls that cluster ([kind runbook](../runbooks/kind.md#what-it-means)). Deploy only branches you trust.
- `plat cost` isn't built yet.

## Proof

- **A game, end to end:** `make smoke` and `make kind-smoke` have bots play a full game against compose and against kind.
- **The web UI, in browsers:** `make e2e` plays two players through a private room, a game and a reload in Chromium, Firefox and WebKit at phone size, with axe-core's WCAG 2 A and AA rules on every screen of the game ([ADR 0126](../adr/0126-axe-checks-every-screen-in-the-browser-tests.md)), and the `e2e` check does it on Linux for every pull request that touches the stack ([ADR 0119](../adr/0119-browser-tests-play-the-whole-stack-on-incredibuild-linux.md)). The `e2e-fake` check plays the same tests against a fake game server on Linux and Windows ([ADR 0120](../adr/0120-browser-tests-on-windows-and-macos-play-a-fake-game.md)), and the `macos` workflow does on macOS, twice a week ([ADR 0191](../adr/0191-macos-tests-in-their-own-workflow-twice-a-week.md)).
- **Scaling was tried locally:** KEDA's autoscaling and rolling restarts under load were measured on kind ([game load](../benchmarks/game-load.md#keda-on-kind-2026-12-01), [restarts](../benchmarks/game-load.md#rolling-restarts-under-keda-on-kind-2026-12-02)).
- **`plat` has its own tests,** run by `make cli`, and by CI when `platform/cli` changes.
