"""plat bench agents: what N agent pull requests at once do to CI (ADR 0092).

A burst re-opens N commits that agents made in a `plat agents run` as N new pull requests at the same
moment, on whatever fleet RUNNER_FLEET picks, waits for each one's ci.yml run, and measures every job:
queue time, run time, how many ran and waited at once, and how long until every ci-ok was in. The same
commits on every fleet and burst size, so the fleets get the same work and the model is paid once.

Pure functions turn the API's objects into rows and sums; `replay`, `wait_for_runs` and `close` are the
calls out (gh, git), and only they need the agent App's token.
"""

from __future__ import annotations

import csv
import json
import os
import re
import statistics
import subprocess
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass, fields
from datetime import UTC, datetime
from pathlib import Path

from plat import agents as agents_lib
from plat import bench as bench_lib

CI_WORKFLOW = "ci.yml"
CI_OK = "ci-ok"


@dataclass(frozen=True)
class JobRow:
    bench_id: str
    runner_fleet: str  # the RUNNER_FLEET variable during the burst
    burst: int
    pr: int
    pr_created_at: str
    run_id: int
    job: str
    fleet: str  # where the job really ran (runner group), from bench._fleet
    os: str
    label: str
    created_at: str
    started_at: str
    completed_at: str
    queue_s: float
    run_s: float
    conclusion: str


def rows_from_run(bench_id: str, runner_fleet: str, burst: int, pr: int, pr_created_at: str, run_id: int,
                  jobs: list[dict]) -> list[JobRow]:
    """Every job that got a machine (a skipped job never does)."""
    rows = []
    for job in jobs:
        queue = bench_lib._seconds(job.get("created_at"), job.get("started_at"))
        run = bench_lib._seconds(job.get("started_at"), job.get("completed_at"))
        if queue is None or run is None or not job.get("runner_name"):
            continue
        label = (job.get("labels") or ["?"])[0]
        rows.append(JobRow(
            bench_id=bench_id, runner_fleet=runner_fleet, burst=burst, pr=pr, pr_created_at=pr_created_at,
            run_id=run_id, job=job.get("name", ""), fleet=bench_lib._fleet(job), os=bench_lib._os(label),
            label=label, created_at=job.get("created_at", ""), started_at=job.get("started_at", ""),
            completed_at=job.get("completed_at", ""), queue_s=queue, run_s=run,
            conclusion=job.get("conclusion") or "",
        ))
    return rows


def max_overlap(intervals: list[tuple[str, str]]) -> int:
    """The most intervals open at one instant. An interval that ends when another starts doesn't overlap it."""
    events = []
    for start, end in intervals:
        events.append((bench_lib._ts(start), 1))
        events.append((bench_lib._ts(end), -1))
    events.sort(key=lambda e: (e[0], e[1]))  # at the same instant, ends (-1) before starts (+1)
    current = best = 0
    for _, delta in events:
        current += delta
        best = max(best, current)
    return best


@dataclass(frozen=True)
class BurstSummary:
    bench_id: str
    runner_fleet: str
    burst: int
    prs: int
    jobs: int
    ci_ok_passed: int
    makespan_s: float  # first pull request opened -> last ci-ok finished
    pr_to_ci_ok_median_s: float
    pr_to_ci_ok_max_s: float
    queue_median_s: float
    queue_p95_s: float
    queue_max_s: float
    max_running: int
    max_queued: int
    max_running_incredibuild: int


def summarize(rows: list[JobRow]) -> list[BurstSummary]:
    out = []
    for bench_id in sorted({r.bench_id for r in rows}):
        mine = [r for r in rows if r.bench_id == bench_id]
        prs = sorted({r.pr for r in mine})
        ci_ok = {r.pr: r for r in mine if r.job == CI_OK}
        opened = {r.pr: bench_lib._ts(r.pr_created_at) for r in mine}
        to_ok = [(bench_lib._ts(ci_ok[p].completed_at) - opened[p]).total_seconds() for p in prs if p in ci_ok]
        last_ok = max((bench_lib._ts(r.completed_at) for r in ci_ok.values()), default=None)
        queues = [r.queue_s for r in mine]
        out.append(BurstSummary(
            bench_id=bench_id,
            runner_fleet=mine[0].runner_fleet,
            burst=mine[0].burst,
            prs=len(prs),
            jobs=len(mine),
            ci_ok_passed=sum(1 for r in ci_ok.values() if r.conclusion == "success"),
            makespan_s=round((last_ok - min(opened.values())).total_seconds(), 1) if last_ok else 0.0,
            pr_to_ci_ok_median_s=round(statistics.median(to_ok), 1) if to_ok else 0.0,
            pr_to_ci_ok_max_s=round(max(to_ok), 1) if to_ok else 0.0,
            queue_median_s=round(statistics.median(queues), 1),
            queue_p95_s=bench_lib.percentile(queues, 95),
            queue_max_s=max(queues),
            max_running=max_overlap([(r.started_at, r.completed_at) for r in mine]),
            max_queued=max_overlap([(r.created_at, r.started_at) for r in mine if r.queue_s > 0]),
            max_running_incredibuild=max_overlap(
                [(r.started_at, r.completed_at) for r in mine if r.fleet == "incredibuild"]),
        ))
    return out


def markdown(summaries: list[BurstSummary]) -> str:
    lines = [
        "| fleet | burst | jobs | ci-ok passed | all ci-ok in (min) | PR to ci-ok median / max (min) "
        "| queue median / p95 / max (s) | most running at once (Incredibuild) | most waiting at once |",
        "|---|---|---|---|---|---|---|---|---|",
    ]
    for s in summaries:
        lines.append(
            f"| {s.runner_fleet} | {s.burst} | {s.jobs} | {s.ci_ok_passed}/{s.prs} | {s.makespan_s / 60:.1f} "
            f"| {s.pr_to_ci_ok_median_s / 60:.1f} / {s.pr_to_ci_ok_max_s / 60:.1f} "
            f"| {s.queue_median_s:.0f} / {s.queue_p95_s:.0f} / {s.queue_max_s:.0f} "
            f"| {s.max_running} ({s.max_running_incredibuild}) | {s.max_queued} |"
        )
    return "\n".join(lines)


def append_csv(rows: list[JobRow], path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    new = not path.exists()
    with path.open("a", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=[fld.name for fld in fields(JobRow)], lineterminator="\n")
        if new:
            writer.writeheader()
        for row in rows:
            writer.writerow(asdict(row))


def read_csv(path: Path) -> list[JobRow]:
    numeric = {"burst": int, "pr": int, "run_id": int, "queue_s": float, "run_s": float}
    with path.open(newline="", encoding="utf-8") as f:
        return [JobRow(**{k: numeric.get(k, str)(v) for k, v in row.items()}) for row in csv.DictReader(f)]


def replay_branch(bench_id: str, issue: int) -> str:
    return f"agent/bench-{bench_id}-{issue}"


def bench_id_for(runner_fleet: str, burst: int, now: datetime) -> str:
    return f"{runner_fleet}-b{burst}-{now:%m%dT%H%M%S}"


def pick_commits(manifest: dict, burst: int) -> list[dict]:
    """The first `burst` agents of a run that pushed a commit and opened a pull request."""
    done = [a for a in manifest["agents"] if a.get("sha") and a.get("pr")]
    if len(done) < burst:
        raise agents_lib.AgentError(f"a burst of {burst} needs {burst} agent commits; run {manifest['run_id']} has {len(done)}")
    return done[:burst]


# ---------------------------------------------------------------- calls out


def replay(main: Path, repo: str, bench_id: str, picked: list[dict], token: agents_lib.Token) -> dict[int, int]:
    """Pushes every branch in one push, then opens the N pull requests at once. Returns PR -> issue."""
    refspecs = [f"{a['sha']}:refs/heads/{replay_branch(bench_id, a['issue'])}" for a in picked]
    env = {**os.environ, "AGENT_GIT_TOKEN": token.token, "GIT_TERMINAL_PROMPT": "0"}
    subprocess.run(["git", *agents_lib.credential_args(), "push", f"https://github.com/{repo}.git", *refspecs],
                   cwd=main, env=env, check=True, capture_output=True, text=True)
    gh_env = {**os.environ, "GH_TOKEN": token.token, "GH_PROMPT_DISABLED": "1"}

    def open_pr(a: dict) -> tuple[int, int]:
        body = (f"A replay of #{a['pr']} for `plat bench agents` (burst `{bench_id}`, ADR 0092). "
                "Not for merge: closed, and its branch deleted, when the burst's CI is done.")
        out = subprocess.run(
            ["gh", "pr", "create", "--repo", repo, "--draft", "--base", "main", "--head", replay_branch(bench_id, a["issue"]),
             "--title", f"bench {bench_id}: {a['title']}"[:240], "--body", body],
            env=gh_env, check=True, capture_output=True, text=True).stdout
        return int(re.search(r"/pull/(\d+)", out).group(1)), int(a["issue"])  # type: ignore[union-attr]

    with ThreadPoolExecutor(max_workers=len(picked)) as pool:
        return dict(pool.map(open_pr, picked))


def gh_api(path: str) -> dict:
    return json.loads(subprocess.run(["gh", "api", path], check=True, capture_output=True, text=True).stdout)


def wait_for_runs(repo: str, branches: dict[int, str], timeout_s: int, echo: Callable[[str], None],
                  poll_s: int = 30) -> dict[int, dict]:
    """Each pull request's ci.yml run, once all of them are completed. PR -> run."""
    deadline = time.monotonic() + timeout_s
    runs: dict[int, dict] = {}
    while True:
        for pr, branch in branches.items():
            listing = gh_api(f"repos/{repo}/actions/workflows/{CI_WORKFLOW}/runs?branch={branch}&event=pull_request&per_page=5")
            found = listing.get("workflow_runs") or []
            if found:
                runs[pr] = found[0]
        done = [pr for pr, r in runs.items() if r.get("status") == "completed"]
        echo(f"  {len(done)}/{len(branches)} ci runs completed")
        if len(done) == len(branches):
            return runs
        if time.monotonic() > deadline:
            raise agents_lib.AgentError(f"timed out: {len(done)} of {len(branches)} ci runs completed")
        time.sleep(poll_s)


def close(repo: str, prs: list[int], token: agents_lib.Token) -> None:
    gh_env = {**os.environ, "GH_TOKEN": token.token, "GH_PROMPT_DISABLED": "1"}
    for pr in prs:
        subprocess.run(["gh", "pr", "close", str(pr), "--repo", repo, "--delete-branch"], env=gh_env, capture_output=True)


def measure(repo: str, bench_id: str, runner_fleet: str, burst: int, runs: dict[int, dict]) -> list[JobRow]:
    rows: list[JobRow] = []
    for pr, run in sorted(runs.items()):
        created = gh_api(f"repos/{repo}/pulls/{pr}")["created_at"]
        jobs = bench_lib._gh_all(f"repos/{repo}/actions/runs/{run['id']}/attempts/{run.get('run_attempt', 1)}/jobs?per_page=100", "jobs")
        rows += rows_from_run(bench_id, runner_fleet, burst, pr, created, int(run["id"]), jobs)
    return rows


def now() -> datetime:
    return datetime.now(UTC)
