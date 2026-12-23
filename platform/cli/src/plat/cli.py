"""plat's commands (ADR 0066): `plat bench ci` and `plat bench agents`, prod's lifecycle, `plat env up/down`,
`plat status` and `plat doctor` (ADR 0049), many agents at once, `plat agents run` (ADRs 0090-0092), and a new
service on the golden path, `plat new-service` (ADR 0102)."""

from __future__ import annotations

import json
import os
from datetime import UTC, datetime
from pathlib import Path
from typing import Optional

import typer

from plat import agents as agents_lib
from plat import bench as bench_lib
from plat import bench_agents as bench_agents_lib
from plat import env as env_lib
from plat import new_service as new_service_lib

app = typer.Typer(help="The Rarebit platform's command line.", no_args_is_help=True)
bench = typer.Typer(help="Measurements.", no_args_is_help=True)
app.add_typer(bench, name="bench")
env = typer.Typer(help="Prod's environment on AWS: up and down (platform/env.sh, docs/runbooks/eks.md).", no_args_is_help=True)
app.add_typer(env, name="env")
agents = typer.Typer(
    help="Headless Claude Code agents, one issue each, in sandboxed worktrees (docs/runbooks/agents.md).",
    no_args_is_help=True,
)
app.add_typer(agents, name="agents")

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
    enabled = env_lib.probe(["gh", "variable", "get", "AWS_ENABLED"], cwd=root)
    typer.echo(f"Nightly teardown: {env_lib.nightly_teardown(enabled, keep, now)}")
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


@app.command("new-service")
def new_service(
    name: str = typer.Argument(..., help="The service's name: lowercase letters, digits and single hyphens"),
    repositories_only: bool = typer.Option(
        False, "--repositories-only", help="Step 1: only its image repositories (an infra pull request, applied from main)"
    ),
    description: Optional[str] = typer.Option(None, help="One sentence: what it does (the catalog's description)"),
    owner: Optional[str] = typer.Option(None, help="Who's accountable for it: a GitHub login (catalog/README.md)"),
    tier: Optional[int] = typer.Option(None, help="How players feel an outage: 1, 2 or 3 (catalog/README.md → Tiers)"),
    dry_run: bool = typer.Option(False, "--dry-run", help="Show what it would write, write nothing"),
) -> None:
    """A new service on the golden path, in two pull requests (ADR 0102). Step 1, --repositories-only: its two
    image repositories in ECR's list, applied from main once merged. Step 2, with --description, --owner and
    --tier: a Go HTTP service with the runtime contract, its image and tests, the shared chart's values per
    environment, its catalog entry and runbook, and its place in CI, the Makefile and the previews. It writes
    files only, in this checkout: commit them on a branch."""
    root = bench_lib.repo_root()
    given = [o for o, v in (("--description", description), ("--owner", owner), ("--tier", tier)) if v is not None]
    try:
        if repositories_only:
            if given:
                raise new_service_lib.ScaffoldError(f"--repositories-only takes no {', '.join(given)}")
            result = new_service_lib.plan_repositories(root, name)
        else:
            if len(given) != 3:
                raise new_service_lib.ScaffoldError("give --description, --owner and --tier, or --repositories-only")
            spec = new_service_lib.Spec(name=name, description=description, owner=owner, tier=tier)
            result = new_service_lib.plan(root, spec)
    except new_service_lib.ScaffoldError as exc:
        raise _refused(exc) from exc
    for rel in sorted(result.new):
        typer.echo(f"  new     {rel.as_posix()}")
    for rel in sorted(result.edits):
        typer.echo(f"  change  {rel.as_posix()}")
    if dry_run:
        typer.echo(f"\n--dry-run: {len(result.new)} new files and {len(result.edits)} changes, nothing written")
        return
    new_service_lib.write(root, result)
    if repositories_only:
        typer.echo(f"\n{name}'s image repositories are in {new_service_lib.SHARED.as_posix()}.")
        typer.echo(new_service_lib.next_steps_repositories(name))
        return
    typer.echo(f"\nMade {name}: {len(result.new)} new files, {len(result.edits)} changed.")
    typer.echo(new_service_lib.next_steps(spec))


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


def _refused(exc: Exception) -> typer.Exit:
    typer.echo(f"refused: {exc}", err=True)
    return typer.Exit(1)


def _mint(repo: str) -> agents_lib.Token:
    app_id, key = agents_lib.app_config(dict(os.environ))
    return agents_lib.installation_token(repo, agents_lib.app_jwt(app_id, key))


@agents.command("run")
def agents_run(
    count: int = typer.Option(1, min=1, max=20, help="How many agents at once, one open agent-task issue each"),
    issue: list[int] = typer.Option([], "--issue", help="These issues instead of the oldest ones (repeat it)"),
    model: str = typer.Option("sonnet", help="The model every agent uses"),
    budget_usd: float = typer.Option(3.0, min=0.1, max=20, help="Each agent's dollar cap at list price (--max-budget-usd)"),
    max_turns: int = typer.Option(80, min=5, max=300, help="Each agent's turn cap"),
    timeout_min: int = typer.Option(45, min=5, max=240, help="Each agent is stopped after this long"),
    dry_run: bool = typer.Option(False, "--dry-run", help="Pick the issues and show the worst-case cost, start nothing (works while LLM_ENABLED is off)"),
    yes: bool = typer.Option(False, "--yes", "-y", help="Don't ask before starting the agents"),
) -> None:
    """N agents at once, each in its own worktree beside the checkout, each ending in a pull request opened by
    the agent App. Refused while LLM_ENABLED isn't true, or when the worst case passes the monthly cap; stopped
    when LLM_ENABLED turns off mid-run, on Ctrl-C, SIGTERM or SIGHUP."""
    opts = agents_lib.RunOptions(count=len(issue) or count, model=model, budget_usd=budget_usd, max_turns=max_turns,
                                 timeout_min=timeout_min, issues=tuple(issue), dry_run=dry_run)
    try:
        run_dir, records = agents_lib.run_agents(opts, typer.echo, lambda q: yes or typer.confirm(q, abort=True))
    except agents_lib.AgentError as exc:
        raise _refused(exc) from exc
    if run_dir is None:
        return
    opened = [r for r in records if r.pr]
    typer.echo(f"\nrun {run_dir.name}: {len(opened)} of {len(records)} agents opened a pull request "
               f"(${sum(r.cost_usd for r in records):.2f} at list price as reported, ${sum(r.charged_usd for r in records):.2f} "
               f"in the ledger). Logs: {run_dir}")
    raise typer.Exit(0 if len(opened) == len(records) else 1)


@agents.command("clean")
def agents_clean(run_id: str = typer.Argument(..., help="The run whose worktrees and local branches go")) -> None:
    """Removes a run's clones and caches. Its pull requests, and the mirror's copy of its commits, stay."""
    try:
        done = agents_lib.clean_run(agents_lib.agents_home(dict(os.environ)), run_id)
    except agents_lib.AgentError as exc:
        raise _refused(exc) from exc
    typer.echo(f"removed the clones and caches of {len(done)} agents: {', '.join(done)}")


@agents.command("settings")
def agents_settings() -> None:
    """Prints the settings an agent runs with (permissions and sandbox), for issue 0 of a run named example."""
    layout = agents_lib.Layout(agents_lib.agents_home(dict(os.environ)), "example")
    typer.echo(json.dumps(agents_lib.agent_settings(layout, 0, Path.home()), indent=2))


@bench.command("agents")
def bench_agents(
    from_run: str = typer.Option("", "--from", help="The `plat agents run` whose commits to replay"),
    stand_in: bool = typer.Option(
        False, "--stand-in", help="Commits plat makes itself instead, one line per backlog issue's area, no model"
    ),
    burst: int = typer.Option(1, min=1, max=20, help="How many pull requests to open at once"),
    agent_prs: bool = typer.Option(False, "--agent-prs", help="Measure the run's own pull requests instead"),
    report: bool = typer.Option(False, "--report", help="Only print the table of every burst in the CSV"),
    remeasure: bool = typer.Option(
        False, "--remeasure", help="Read every recorded run's jobs again from the Actions API and rewrite the CSV"
    ),
    timeout_min: int = typer.Option(120, min=5, max=360, help="Give up waiting for CI after this long"),
    keep: bool = typer.Option(False, "--keep", help="Leave the replay pull requests open"),
    repo: str = typer.Option(agents_lib.REPO, help="owner/name"),
    out: Optional[Path] = typer.Option(
        None, help="Where the rows go [default: docs/benchmarks/data/parallel-agents.csv in this checkout]"
    ),
) -> None:
    """A burst: N agent commits (or N stand-ins) opened as N pull requests at once on the current RUNNER_FLEET;
    waits for CI and records every job (ADR 0092). The pull requests are closed, and their branches deleted,
    at the end."""
    if out is None:
        out = bench_lib.repo_root() / "docs" / "benchmarks" / "data" / "parallel-agents.csv"
    if remeasure:
        rows = bench_agents_lib.remeasure(repo, bench_agents_lib.read_csv(out))
        bench_agents_lib.write_csv(rows, out)
        typer.echo(f"{len(rows)} jobs -> {out}")
    if report or remeasure:
        typer.echo(bench_agents_lib.markdown(bench_agents_lib.summarize(bench_agents_lib.read_csv(out))))
        return
    if bool(from_run) == stand_in:
        raise _refused(ValueError("give either --from RUN_ID or --stand-in"))
    if stand_in and agent_prs:
        raise _refused(ValueError("--agent-prs needs --from RUN_ID"))
    layout = agents_lib.Layout(agents_lib.agents_home(dict(os.environ)), from_run or "stand-in")
    try:
        fleet = agents_lib.gh_variable("RUNNER_FLEET", repo) or "policy"
        if agent_prs:
            manifest = agents_lib.load_manifest(layout.run_dir)
            picked = [a for a in manifest["agents"] if a.get("pr")]
            bench_id = f"agents-{from_run}"
            prs = {int(a["pr"]): a["branch"] for a in picked}
            runs = bench_agents_lib.wait_for_runs(repo, prs, timeout_min * 60, typer.echo)
            burst = len(picked)
        else:
            bench_id = bench_agents_lib.bench_id_for(fleet, burst, bench_agents_lib.now())
            if stand_in:
                bench_id = f"si-{bench_id}"
                agents_lib.ensure_mirror(layout, repo)
            else:
                picked = bench_agents_lib.pick_commits(agents_lib.load_manifest(layout.run_dir), burst)
            token = _mint(repo)
            try:
                if stand_in:
                    bot = agents_lib.github("GET", f"/users/{token.app_slug}%5Bbot%5D", token.token)
                    identity = agents_lib.bot_identity(token.app_slug, int(bot["id"]))
                    picked = bench_agents_lib.stand_ins(layout.mirror, burst, bench_id, identity)
                opened = bench_agents_lib.replay(layout.mirror, repo, bench_id, picked, token)
            finally:
                agents_lib.revoke(token)
            typer.echo(f"burst {bench_id}: opened {sorted(opened)}")
            prs = {pr: bench_agents_lib.replay_branch(bench_id, issue) for pr, issue in opened.items()}
            try:
                runs = bench_agents_lib.wait_for_runs(repo, prs, timeout_min * 60, typer.echo)
            finally:
                if not keep:
                    closer = _mint(repo)
                    try:
                        bench_agents_lib.close(repo, sorted(prs), closer)
                    finally:
                        agents_lib.revoke(closer)
    except agents_lib.AgentError as exc:
        raise _refused(exc) from exc
    rows = bench_agents_lib.measure(repo, bench_id, fleet, burst, runs)
    bench_agents_lib.append_csv(rows, out)
    typer.echo(f"{len(rows)} jobs -> {out}")
    typer.echo(bench_agents_lib.markdown(bench_agents_lib.summarize(rows)))


if __name__ == "__main__":
    app()
