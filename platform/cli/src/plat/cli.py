"""plat's commands (ADR 0066). `plat bench ci` is the first; `plat env`, `status` and `doctor` come next."""

from __future__ import annotations

from pathlib import Path
from typing import Optional

import typer

from plat import bench as bench_lib

app = typer.Typer(help="The Rarebit platform's command line.", no_args_is_help=True)
bench = typer.Typer(help="Measurements.", no_args_is_help=True)
app.add_typer(bench, name="bench")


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
