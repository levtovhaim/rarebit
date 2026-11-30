"""CI runner measurements: job and step timings from the GitHub Actions API (ADR 0065).

Pure functions turn the API's job objects into rows and sum them up; `fetch_*` call `gh api`, so they
use the caller's own GitHub login and nothing is stored.
"""

from __future__ import annotations

import csv
import json
import math
import statistics
import subprocess
from collections import defaultdict
from dataclasses import asdict, dataclass, fields
from datetime import datetime
from pathlib import Path

COMPILE_STEP = "Compile"  # the step in runner-edge.yml whose duration is the compile benchmark


@dataclass(frozen=True)
class Row:
    """One job of one run attempt."""

    run_id: int
    attempt: int
    job: str
    kind: str  # startup, compile or other, from the job's name
    fleet: str  # github or incredibuild, from the runner group GitHub reports
    os: str  # linux, windows or macos, from the label the job asked for
    label: str
    runner_name: str
    created_at: str
    started_at: str
    completed_at: str
    queue_s: float  # created -> started: waiting for a machine
    run_s: float  # started -> completed
    compile_s: float | None  # the Compile step's own duration, for compile jobs


def _ts(value: str | None) -> datetime | None:
    if not value:
        return None
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def _seconds(start: str | None, end: str | None) -> float | None:
    a, b = _ts(start), _ts(end)
    if a is None or b is None:
        return None
    return round((b - a).total_seconds(), 1)


def _fleet(job: dict) -> str:
    group = (job.get("runner_group_name") or "").lower()
    labels = [lbl.lower() for lbl in job.get("labels") or []]
    if group == "incredibuild" or any(lbl.startswith("incredibuild-") for lbl in labels):
        return "incredibuild"
    return "github"


def _os(label: str) -> str:
    label = label.lower()
    if "windows" in label:
        return "windows"
    if "macos" in label:
        return "macos"
    return "linux"


def _kind(name: str) -> str:
    first = name.split(" ", 1)[0].lower()
    return first if first in ("startup", "compile") else "other"


def rows_from_jobs(run_id: int, attempt: int, jobs: list[dict]) -> list[Row]:
    """The rows of one run attempt: every finished job with a machine (skipped jobs have none)."""
    rows = []
    for job in jobs:
        queue = _seconds(job.get("created_at"), job.get("started_at"))
        run = _seconds(job.get("started_at"), job.get("completed_at"))
        if queue is None or run is None or not job.get("runner_name"):
            continue
        label = (job.get("labels") or ["?"])[0]
        compile_s = None
        for step in job.get("steps") or []:
            if step.get("name") == COMPILE_STEP and step.get("conclusion") == "success":
                compile_s = _seconds(step.get("started_at"), step.get("completed_at"))
        rows.append(
            Row(
                run_id=run_id,
                attempt=attempt,
                job=job.get("name", ""),
                kind=_kind(job.get("name", "")),
                fleet=_fleet(job),
                os=_os(label),
                label=label,
                runner_name=job.get("runner_name", ""),
                created_at=job.get("created_at", ""),
                started_at=job.get("started_at", ""),
                completed_at=job.get("completed_at", ""),
                queue_s=queue,
                run_s=run,
                compile_s=compile_s,
            )
        )
    return rows


def percentile(values: list[float], p: float) -> float:
    """The nearest-rank percentile: a value that was measured, never one between two."""
    if not values:
        raise ValueError("no values")
    ordered = sorted(values)
    rank = max(1, math.ceil(p / 100 * len(ordered)))
    return ordered[rank - 1]


@dataclass(frozen=True)
class Summary:
    kind: str
    fleet: str
    os: str
    attempt: int
    n: int
    queue_median_s: float
    queue_p95_s: float
    compile_median_s: float | None


def summarize(rows: list[Row]) -> list[Summary]:
    """Per kind, fleet, OS and attempt (1 is cold; a re-run is warm): queue time and compile time."""
    groups: dict[tuple[str, str, str, int], list[Row]] = defaultdict(list)
    for row in rows:
        if row.kind != "other":
            groups[(row.kind, row.fleet, row.os, row.attempt)].append(row)
    out = []
    for (kind, fleet, os_, attempt), members in sorted(groups.items()):
        queues = [m.queue_s for m in members]
        compiles = [m.compile_s for m in members if m.compile_s is not None]
        out.append(
            Summary(
                kind=kind,
                fleet=fleet,
                os=os_,
                attempt=attempt,
                n=len(members),
                queue_median_s=round(statistics.median(queues), 1),
                queue_p95_s=percentile(queues, 95),
                compile_median_s=round(statistics.median(compiles), 1) if compiles else None,
            )
        )
    return out


def markdown(summaries: list[Summary]) -> str:
    lines = [
        "| kind | fleet | OS | attempt | jobs | queue median (s) | queue p95 (s) | compile median (s) |",
        "|---|---|---|---|---|---|---|---|",
    ]
    for s in summaries:
        compile_s = "" if s.compile_median_s is None else f"{s.compile_median_s}"
        lines.append(
            f"| {s.kind} | {s.fleet} | {s.os} | {s.attempt} | {s.n} | {s.queue_median_s} | {s.queue_p95_s} | {compile_s} |"
        )
    return "\n".join(lines)


def write_csv(rows: list[Row], path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=[fld.name for fld in fields(Row)], lineterminator="\n")
        writer.writeheader()
        for row in rows:
            writer.writerow(asdict(row))


def _gh(args: list[str]) -> object:
    out = subprocess.run(["gh", "api", *args], check=True, capture_output=True, text=True).stdout
    return json.loads(out)


def _gh_all(path: str, key: str) -> list[dict]:
    """Every item of a paged list: gh fetches each page (--paginate) and returns them as one JSON array of
    pages (--slurp); their `key` lists are joined here. Without --slurp, gh prints one JSON document per
    page, which json.loads refuses (a burst of 20 on 5 runners is over 100 jobs, so 2 pages)."""
    pages = _gh([path, "--paginate", "--slurp"])
    return [item for page in pages for item in page.get(key, [])]  # type: ignore[union-attr]


def fetch_rows(repo: str, workflow: str, runs: int) -> list[Row]:
    """The last `runs` completed runs of a workflow (at most 100: one page), every attempt of each."""
    listing = _gh([f"repos/{repo}/actions/workflows/{workflow}/runs?status=completed&per_page={runs}"])
    rows: list[Row] = []
    for run in listing.get("workflow_runs", [])[:runs]:  # type: ignore[union-attr]
        for attempt in range(1, int(run.get("run_attempt", 1)) + 1):
            jobs = _gh_all(f"repos/{repo}/actions/runs/{run['id']}/attempts/{attempt}/jobs?per_page=100", "jobs")
            rows.extend(rows_from_jobs(int(run["id"]), attempt, jobs))
    return rows


def repo_root() -> Path:
    """The checkout's top directory, so the default output lands in the repository from any directory in it."""
    out = subprocess.run(["git", "rev-parse", "--show-toplevel"], check=True, capture_output=True, text=True).stdout
    return Path(out.strip())
