# plat

The platform's command line (ADR 0066): Python with Typer, its dependencies locked by uv (`uv.lock`).

```bash
cd platform/cli
uv run plat --help
uv run plat bench ci --runs 5          # job and step timings of runner-edge.yml's last 5 runs (ADR 0065)
```

| Command | What it does |
|---|---|
| `plat bench ci` | Reads every job's and step's timestamps of a workflow's last runs from the Actions API, with `gh`'s own login, and writes one CSV row per job (`docs/benchmarks/data/runner-edge.csv` in the checkout by default, from any directory in it) and a table of queue and compile times per fleet, OS and attempt (1 is cold, a re-run warm). |

`plat env up/down`, `plat status` and `plat doctor` come next; until then, `bash platform/env.sh` (ADR 0049).

Tests: `make cli` (`uv sync --locked`, then pytest).
