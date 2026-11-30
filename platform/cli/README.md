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
```

| Command | What it does |
|---|---|
| `plat bench ci` | Reads every job's and step's timestamps of a workflow's last runs from the Actions API, with `gh`'s own login, and writes one CSV row per job (`docs/benchmarks/data/runner-edge.csv` in the checkout by default, from any directory in it) and a table of queue and compile times per fleet, OS and attempt (1 is cold, a re-run warm). |

| `plat doctor` | Checks the tools against `.mise.toml`'s pins, that AWS knows you in the project account, that `RAREBIT_ADMIN_CIDR` is your address (the only one the cluster's API answers), and `gh`'s login. Exits 1 if one fails. It never prints the account ID or the address. |
| `plat status` | Read-only: whether you're logged in to AWS, when the nightly teardown runs next and whether `KEEP_ALIVE_UNTIL` keeps prod up (ADR 0075), then `platform/env.sh status`: the cluster, its nodes, the game's link, Argo CD's Applications and everything that bills. |
| `plat env up` | Shows prod's cost per hour (`docs/cost.md`), asks, then runs `platform/env.sh up`: network, cluster and Argo CD by Terraform, the rest from git (ADR 0070). `--yes` asks nothing. It changes AWS: a person runs it (CLAUDE.md rule 2). |
| `plat env down` | Runs `platform/env.sh down`: Postgres's last backup, the services and their ALB, Karpenter's nodes, then Terraform and the leak check. It asks once; `--yes` asks nothing. |

`plat env` wraps `platform/env.sh` rather than redo it (ADR 0049): the steps stay in one place, which the runbook and the nightly teardown use too ([docs/runbooks/eks.md](../../docs/runbooks/eks.md)). Run it in WSL from the repo, with mise's tools, after `aws login --profile rarebit`.

Tests: `make cli` (`uv sync --locked`, then pytest).
