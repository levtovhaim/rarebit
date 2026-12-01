"""plat bench agents: what N agent pull requests at once do to CI (ADR 0092).

A burst re-opens N commits that agents made in a `plat agents run` as N new pull requests at the same
moment, on whatever fleet RUNNER_FLEET picks, waits for each one's ci.yml run, and measures every job:
queue time, run time, how many ran and waited at once, and how long until every ci-ok was in. The same
commits on every fleet and burst size, so the fleets get the same work and the model is paid once.

Without an agent run, `--stand-in` makes the burst's commits itself: one line in one file of each backlog
issue's area. CI picks its checks by path (ci/checks.yaml), so a stand-in runs the same jobs an agent's
commit in that area would, and no model runs at all.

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
import tempfile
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
NO_MACHINE = "none"  # the fleet of a job that was cancelled or timed out before any runner took it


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
    """Every job that queued: the ones a runner took, and the ones cancelled or timed out before any did
    (fleet "none", their whole life counted as queue, no start). A skipped job never queues."""
    rows = []
    for job in jobs:
        if job.get("conclusion") == "skipped":
            continue
        if job.get("runner_name"):
            started = job.get("started_at") or ""
            queue = bench_lib._seconds(job.get("created_at"), started)
            run = bench_lib._seconds(started, job.get("completed_at"))
            fleet = bench_lib._fleet(job)
        else:
            started, run, fleet = "", 0.0, NO_MACHINE
            queue = bench_lib._seconds(job.get("created_at"), job.get("completed_at"))
        if queue is None or run is None:
            continue
        label = (job.get("labels") or ["?"])[0]
        rows.append(JobRow(
            bench_id=bench_id, runner_fleet=runner_fleet, burst=burst, pr=pr, pr_created_at=pr_created_at,
            run_id=run_id, job=job.get("name", ""), fleet=fleet, os=bench_lib._os(label),
            label=label, created_at=job.get("created_at", ""), started_at=started,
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
    max_running_github: int
    jobs_failed: int  # every job but ci-ok that ended in failure
    jobs_without_machine: int  # cancelled or timed out before any runner took them


def summarize(rows: list[JobRow]) -> list[BurstSummary]:
    out = []
    order = {r.bench_id: (r.runner_fleet, r.burst, r.bench_id) for r in rows}  # by fleet, size, then time
    for bench_id in sorted(order, key=order.__getitem__):
        mine = [r for r in rows if r.bench_id == bench_id]
        prs = sorted({r.pr for r in mine})
        ci_ok = {r.pr: r for r in mine if r.job == CI_OK}
        opened = {r.pr: bench_lib._ts(r.pr_created_at) for r in mine}
        to_ok = [(bench_lib._ts(ci_ok[p].completed_at) - opened[p]).total_seconds() for p in prs if p in ci_ok]
        last_ok = max((bench_lib._ts(r.completed_at) for r in ci_ok.values()), default=None)
        queues = [r.queue_s for r in mine]
        ran = [r for r in mine if r.fleet != NO_MACHINE]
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
            max_running=max_overlap([(r.started_at, r.completed_at) for r in ran]),
            max_queued=max_overlap([(r.created_at, r.started_at or r.completed_at) for r in mine if r.queue_s > 0]),
            max_running_incredibuild=max_overlap(
                [(r.started_at, r.completed_at) for r in ran if r.fleet == "incredibuild"]),
            max_running_github=max_overlap(
                [(r.started_at, r.completed_at) for r in ran if r.fleet != "incredibuild"]),
            jobs_failed=sum(1 for r in mine if r.job != CI_OK and r.conclusion == "failure"),
            jobs_without_machine=len(mine) - len(ran),
        ))
    return out


def markdown(summaries: list[BurstSummary]) -> str:
    lines = [
        "| fleet | burst | jobs | ci-ok passed | all ci-ok in (min) | PR to ci-ok median / max (min) "
        "| queue median / p95 / max (s) | most running at once (GitHub / Incredibuild) | most waiting at once "
        "| failed jobs | never got a machine |",
        "|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    for s in summaries:
        source = " (stand-ins)" if s.bench_id.startswith("si-") else ""
        lines.append(
            f"| {s.runner_fleet}{source} | {s.burst} | {s.jobs} | {s.ci_ok_passed}/{s.prs} | {s.makespan_s / 60:.1f} "
            f"| {s.pr_to_ci_ok_median_s / 60:.1f} / {s.pr_to_ci_ok_max_s / 60:.1f} "
            f"| {s.queue_median_s:.0f} / {s.queue_p95_s:.0f} / {s.queue_max_s:.0f} "
            f"| {s.max_running} ({s.max_running_github} / {s.max_running_incredibuild}) | {s.max_queued} | {s.jobs_failed} | {s.jobs_without_machine} |"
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


def write_csv(rows: list[JobRow], path: Path) -> None:
    """The whole file anew (for --remeasure), written beside it first so a failure leaves the old one."""
    tmp = path.with_suffix(".csv.tmp")
    tmp.unlink(missing_ok=True)
    append_csv(rows, tmp)
    tmp.replace(path)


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
    return [{**a, "lead": f"A replay of #{a['pr']}"} for a in done[:burst]]


# ---------------------------------------------------------------- stand-ins: commits plat makes itself

# One file in the area of each `agent-task` issue (#95-#104), in that order: a burst of N takes the first N.
# The file decides which checks run (ci/checks.yaml), so each stand-in fans out like the agent's work would.
STAND_INS: tuple[tuple[int, str, str], ...] = (
    (95, "a category's word list", "data/categories/plant.json"),
    (96, "the game's settings", "apps/game/src/config.ts"),
    (97, "a game metric", "apps/game/src/metrics.ts"),
    (98, "a validator metric", "apps/validator/internal/server/server.go"),
    (99, "a bots option", "apps/bots/src/config.ts"),
    (100, "the page title", "apps/web/src/App.tsx"),
    (101, "the round timer", "apps/web/src/Timer.tsx"),
    (102, "a Grafana panel", "deploy/platform/dashboards/game-overview.yaml"),
    (103, "native's tests", "native/hebrew-normalize/tests/normalize_test.cpp"),
    (104, "the game's README", "apps/game/README.md"),
)
LINE_COMMENT = {".ts": "// {}", ".tsx": "// {}", ".go": "// {}", ".cpp": "// {}", ".yaml": "# {}", ".md": "<!-- {} -->"}


def stand_in_edit(path: str, text: str, tag: str) -> str:
    """One line more that every linter, compiler and test still accepts: a comment at the end, or, in JSON,
    which has none, one more space after the first key."""
    suffix = Path(path).suffix
    if suffix == ".json":
        if '": "' not in text:
            raise agents_lib.AgentError(f"no key to space out in {path}")
        return text.replace('": "', '":  "', 1)
    if suffix not in LINE_COMMENT:
        raise agents_lib.AgentError(f"no stand-in edit for {path}")
    # A blank line first: gofmt wants one between a closing brace and a comment after it.
    return text.rstrip("\n") + "\n\n" + LINE_COMMENT[suffix].format(tag) + "\n"


def _git_bytes(args: list[str], cwd: Path, env: dict[str, str] | None = None, data: bytes | None = None) -> bytes:
    return subprocess.run(["git", *args], cwd=cwd, env=env or agents_lib.git_env(), input=data,
                          capture_output=True, check=True).stdout


def stand_in_commit(mirror: Path, base: str, path: str, tag: str, message: str, identity: tuple[str, str]) -> str:
    """A commit on `base` that changes `path` only, written straight into the bare mirror (a throwaway index,
    no work tree, nothing checked out)."""
    name, email = identity
    text = _git_bytes(["show", f"{base}:{path}"], mirror).decode("utf-8")
    blob = _git_bytes(["hash-object", "-w", "--stdin"], mirror,
                      data=stand_in_edit(path, text, tag).encode("utf-8")).decode().strip()
    mode = _git_bytes(["ls-tree", base, "--", path], mirror).decode().split()[0]
    with tempfile.TemporaryDirectory() as tmp:
        env = agents_lib.git_env({"GIT_INDEX_FILE": str(Path(tmp) / "index"), "GIT_AUTHOR_NAME": name,
                                  "GIT_AUTHOR_EMAIL": email, "GIT_COMMITTER_NAME": name, "GIT_COMMITTER_EMAIL": email})
        _git_bytes(["read-tree", base], mirror, env)
        _git_bytes(["update-index", "--cacheinfo", f"{mode},{blob},{path}"], mirror, env)
        tree = _git_bytes(["write-tree"], mirror, env).decode().strip()
        return _git_bytes(["commit-tree", tree, "-p", base, "-m", message], mirror, env).decode().strip()


def stand_ins(mirror: Path, burst: int, bench_id: str, identity: tuple[str, str],
              table: tuple[tuple[int, str, str], ...] = STAND_INS) -> list[dict]:
    """The first `burst` stand-ins, each on the mirror's current main. Their text names no issue with `#`,
    so the bursts don't fill the issues' timelines with references."""
    if burst > len(table):
        raise agents_lib.AgentError(f"a stand-in burst is at most {len(table)} pull requests")
    base = _git_bytes(["rev-parse", "main^{commit}"], mirror).decode().strip()
    picked = []
    for issue, about, path in table[:burst]:
        message = (f"chore: bench stand-in for issue {issue}'s area ({bench_id})\n\n"
                   f"One comment line in {path}, written by plat bench agents with no model. Never merged.\n")
        sha = stand_in_commit(mirror, base, path, f"stand-in commit of plat bench agents, {bench_id}", message, identity)
        picked.append({"issue": issue, "sha": sha, "title": f"stand-in for {about}",
                       "lead": f"A stand-in for issue {issue}'s area: one line in `{path}`, written by plat with no model"})
    return picked


# ---------------------------------------------------------------- calls out


def replay(mirror: Path, repo: str, bench_id: str, picked: list[dict], token: agents_lib.Token) -> dict[int, int]:
    """Pushes every branch in one push from plat's mirror (which holds the agents' checked commits, or the
    stand-ins), then opens the N pull requests at once. Returns PR -> issue."""
    refspecs = [f"{a['sha']}:refs/heads/{replay_branch(bench_id, a['issue'])}" for a in picked]
    agents_lib.push(mirror, repo, refspecs, token)
    gh_env = {**os.environ, "GH_TOKEN": token.token, "GH_PROMPT_DISABLED": "1"}

    def open_pr(a: dict) -> tuple[int, int]:
        body = (f"{a['lead']}, for `plat bench agents` (burst `{bench_id}`, ADR 0092). "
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


def remeasure(repo: str, rows: list[JobRow]) -> list[JobRow]:
    """Every recorded run's jobs read again from the Actions API with the current rules, so every burst is
    measured the same way. The runs stay readable as long as the repository keeps their logs."""
    keys = sorted({(r.bench_id, r.runner_fleet, r.burst, r.pr, r.pr_created_at, r.run_id) for r in rows})
    out: list[JobRow] = []
    for bench_id, runner_fleet, burst, pr, created, run_id in keys:
        jobs = _with_retries(lambda: _run_jobs(repo, run_id))
        out += rows_from_run(bench_id, runner_fleet, burst, pr, created, run_id, jobs)
    return out


def _run_jobs(repo: str, run_id: int) -> list[dict]:
    attempt = gh_api(f"repos/{repo}/actions/runs/{run_id}").get("run_attempt", 1)
    return bench_lib._gh_all(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100", "jobs")


def _with_retries(call: Callable[[], list[dict]], tries: int = 3, wait_s: float = 5.0) -> list[dict]:
    """A read that fails now and then (a 5xx from the API) is read again; the last failure is raised."""
    for left in range(tries - 1, -1, -1):
        try:
            return call()
        except subprocess.CalledProcessError:
            if not left:
                raise
            time.sleep(wait_s)
    raise AssertionError("unreachable")


def now() -> datetime:
    return datetime.now(UTC)
