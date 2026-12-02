# plat

The platform's command line (ADR 0066): Python with Typer, its dependencies locked by uv (`uv.lock`).

```bash
cd platform/cli
uv run plat --help
uv run plat bench ci --runs 5          # job and step timings of runner-edge.yml's last 5 runs (ADR 0065)
uv run plat doctor                     # is this machine ready for plat env?
uv run plat status                     # what's up, what bills, and tonight's teardown
uv run plat env up                     # prod up: shows the cost per hour, asks, then platform/env.sh up
uv run plat env down                   # prod down: platform/env.sh down, which asks once
uv run plat agents run --count 5       # 5 headless agents at once, one agent-task issue each (asks first)
uv run plat bench agents --from <run> --burst 5   # 5 of that run's commits as 5 pull requests at once
uv run plat bench agents --stand-in --burst 5     # the same with 5 commits plat makes itself, no model
uv run plat new-service hello --repositories-only  # a new service, step 1: its image repositories (ADR 0102)
uv run plat new-service hello --description "Says hello to whoever asks." --owner <login> --tier 3   # step 2
```

| Command | What it does |
|---|---|
| `plat bench ci` | Reads every job's and step's timestamps of a workflow's last runs from the Actions API, with `gh`'s own login, and writes one CSV row per job (`docs/benchmarks/data/runner-edge.csv` in the checkout by default, from any directory in it) and a table of queue and compile times per fleet, OS and attempt (1 is cold, a re-run warm). |
| `plat doctor` | Checks the tools against `.mise.toml`'s pins, that AWS knows you in the project account, that `RAREBIT_ADMIN_CIDR` is your address (the only one the cluster's API answers), and `gh`'s login. Exits 1 if one fails. It never prints the account ID or the address. |
| `plat status` | Read-only: whether you're logged in to AWS, when the nightly teardown runs next and whether `KEEP_ALIVE_UNTIL` keeps prod up (ADR 0075), then `platform/env.sh status`: the cluster, its nodes, the game's link, Argo CD's Applications and everything that bills. |
| `plat env up` | Shows prod's cost per hour (`docs/cost.md`), asks, then runs `platform/env.sh up`: network, cluster and Argo CD by Terraform, the rest from git (ADR 0070). `--yes` asks nothing. It changes AWS: a person runs it (CLAUDE.md rule 2). |
| `plat env down` | Runs `platform/env.sh down`: Postgres's last backup, the services and their ALB, Karpenter's nodes, then Terraform and the leak check. It asks once; `--yes` asks nothing. |
| `plat agents run` | Many headless Claude Code agents at once, one open `agent-task` issue each, each in its own clone in the Linux home under a permission allowlist and Claude Code's OS sandbox (ADR 0091), with no GitHub credential. It fetches each agent's branch into its own mirror, checks the commits (based on main, made by the agent, no protected path, gitleaks), and pushes and opens the pull request as the `rarebit-agents` App, with a token scoped to this repository and to contents + pull requests, revoked right after (ADR 0090). Refused unless `LLM_ENABLED` is `true` and the worst case fits the monthly cap ($10 by default); `LLM_ENABLED` turned off mid-run, Ctrl-C, SIGTERM or SIGHUP stop every session (ADR 0114). `--dry-run` shows the issues and the worst case, also while `LLM_ENABLED` is off. |
| `plat agents clean` | Removes a run's clones and caches; its pull requests, and the mirror's copy of its commits, stay. |
| `plat agents settings` | Prints the permissions and sandbox settings an agent runs with. |
| `plat bench agents` | Replays N of a run's commits as N pull requests at once on the current `RUNNER_FLEET`, waits for CI, records every job (`docs/benchmarks/data/parallel-agents.csv`) and prints the burst's queue and concurrency (ADR 0092); `--stand-in` makes the commits itself instead (one comment line in each backlog issue's area, no model), `--agent-prs` measures the run's own pull requests, `--report` prints every burst so far. |
| `plat new-service` | A new service on the golden path, in two pull requests (ADR 0102, [runbook](../../docs/runbooks/new-service.md)). `--repositories-only` first: the name in `image_services` in `infra/live/_global/shared.hcl`, an infra pull request a person applies from main once merged. Then with `--description`, `--owner` and `--tier`, written into this checkout from `src/plat/templates/service`: a Go HTTP service with the runtime contract, its Dockerfile, tests and image smoke test, the shared chart's values for each environment, its catalog entry and runbook, its check in `ci/checks.yaml` and `ci.yml` (and ci-ok's `needs`), its make targets in the root Makefile, and its place in what a preview runs. It checks everything first and writes nothing when the name is taken (a service, a make target or variable, a CI check), an option is wrong, a file it edits isn't shaped as it expects, or the second step comes before the first. `--dry-run` lists what it would write; each step prints the next. |

Agents: [docs/runbooks/agents.md](../../docs/runbooks/agents.md) has the setup (the App, its key, the sandbox's packages), the caps and the negative controls.

`plat env` wraps `platform/env.sh` rather than redo it (ADR 0049): the steps stay in one place, which the runbook and the nightly teardown use too ([docs/runbooks/eks.md](../../docs/runbooks/eks.md)). Run it in WSL from the repo, with mise's tools, after `aws login --profile rarebit`.

Tests: `make cli` (`uv sync --locked`, then pytest).
