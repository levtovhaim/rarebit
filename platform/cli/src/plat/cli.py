"""plat's commands (ADR 0066): `plat bench ci`, and prod's lifecycle, `plat env up/down`, `plat status`
and `plat doctor` (ADR 0049)."""

from __future__ import annotations

from datetime import UTC, datetime
from pathlib import Path
from typing import Optional

import typer

from plat import bench as bench_lib
from plat import env as env_lib

app = typer.Typer(help="The Rarebit platform's command line.", no_args_is_help=True)
bench = typer.Typer(help="Measurements.", no_args_is_help=True)
app.add_typer(bench, name="bench")
env = typer.Typer(help="Prod's environment on AWS: up and down (platform/env.sh, docs/runbooks/eks.md).", no_args_is_help=True)
app.add_typer(env, name="env")

YES = typer.Option(False, "--yes", "-y", help="Ask nothing: no cost prompt, and Terraform applies its plans as they come")


@env.command("up")
def env_up(yes: bool = YES) -> None:
    """Bring prod up: network, cluster and Argo CD by Terraform, then everything else from git (about 25 min).
    It changes AWS: a person runs it (CLAUDE.md rule 2)."""
    if not yes:
        typer.confirm(
            f"Bring prod up? It costs about ${env_lib.COST_PER_HOUR:.2f}/h until plat env down, "
            "or the nightly teardown (docs/cost.md)",
            abort=True,
        )
    raise typer.Exit(env_lib.run(env_lib.env_command("up", yes), bench_lib.repo_root()))


@env.command("down")
def env_down(yes: bool = YES) -> None:
    """Tear prod down: Postgres's last backup, the services and their ALB, Karpenter's nodes, then Terraform,
    and the leak check (about 20 min). Without --yes, it asks once before it starts."""
    raise typer.Exit(env_lib.run(env_lib.env_command("down", yes), bench_lib.repo_root()))


@app.command("status")
def status() -> None:
    """What's up and what bills (read-only), and whether tonight's teardown will take prod down."""
    root = bench_lib.repo_root()
    now = datetime.now(UTC)
    identity = env_lib.probe(["aws", "sts", "get-caller-identity", "--query", "Arn", "--output", "text"])
    typer.echo(f"AWS: {'logged in' if identity else 'not logged in (aws login --profile rarebit)'}")
    keep = env_lib.probe(["gh", "variable", "get", "KEEP_ALIVE_UNTIL"], cwd=root)
    _, why = env_lib.keep_alive(keep, now)
    typer.echo(f"Nightly teardown: next at {env_lib.next_teardown(now):%Y-%m-%d %H:%M} UTC. {why}")
    code = env_lib.run(env_lib.env_command("status", False), root)
    # env.sh status exits 0 either way; a non-zero code means it couldn't read something.
    raise typer.Exit(code)


@app.command("doctor")
def doctor() -> None:
    """Checks this machine is ready to run plat env: the tools at .mise.toml's versions, the AWS account,
    your address for the cluster's API, and GitHub's login. Exits 1 if one fails."""
    checks = env_lib.doctor_checks(bench_lib.repo_root())
    for c in checks:
        typer.echo(f"{'ok ' if c.ok else 'FAIL'}  {c.name:<12} {c.detail}")
    failed = [c for c in checks if not c.ok]
    if failed:
        typer.echo(f"\n{len(failed)} of {len(checks)} checks failed", err=True)
        raise typer.Exit(1)
    typer.echo(f"\nall {len(checks)} checks passed")


@bench.command("ci")
def bench_ci(
    workflow: str = typer.Option("runner-edge.yml", help="The workflow file whose runs to read"),
    runs: int = typer.Option(5, min=1, max=100, help="How many of its last completed runs"),
    repo: str = typer.Option("levtovhaim/rarebit", help="owner/name"),
    out: Optional[Path] = typer.Option(
        None, help="Where the rows go [default: docs/benchmarks/data/runner-edge.csv in this checkout]"
    ),
) -> None:
    """Job and step timings of a workflow's runs, from the Actions API (gh's login): a CSV of every job,
    and a table of queue and compile times per fleet and OS (ADR 0065)."""
    if out is None:
        out = bench_lib.repo_root() / "docs" / "benchmarks" / "data" / "runner-edge.csv"
    rows = bench_lib.fetch_rows(repo, workflow, runs)
    if not rows:
        typer.echo(f"no finished jobs in the last {runs} runs of {workflow}", err=True)
        raise typer.Exit(1)
    bench_lib.write_csv(rows, out)
    typer.echo(f"{len(rows)} jobs -> {out}")
    typer.echo(bench_lib.markdown(bench_lib.summarize(rows)))


if __name__ == "__main__":
    app()
