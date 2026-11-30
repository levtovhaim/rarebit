"""plat bench ci, without GitHub: the API's job objects in, rows and sums out."""

from __future__ import annotations

import csv
from pathlib import Path

import pytest

from plat import bench


def job(name, label, created, started, completed, group="GitHub Actions", runner="GitHub Actions 7", steps=None):
    return {
        "name": name,
        "labels": [label],
        "runner_group_name": group,
        "runner_name": runner,
        "created_at": created,
        "started_at": started,
        "completed_at": completed,
        "steps": steps or [],
    }


JOBS = [
    job("startup github linux 1", "ubuntu-24.04", "2026-11-30T10:00:00Z", "2026-11-30T10:00:03Z", "2026-11-30T10:00:10Z"),
    job("startup github linux 2", "ubuntu-24.04", "2026-11-30T10:00:00Z", "2026-11-30T10:00:05Z", "2026-11-30T10:00:12Z"),
    job(
        "startup incredibuild linux 1",
        "incredibuild-ubuntu-2404",
        "2026-11-30T10:00:00Z",
        "2026-11-30T10:02:30Z",
        "2026-11-30T10:02:40Z",
        group="incredibuild",
        runner="Incredibuild-run-1",
    ),
    job(
        "compile github windows",
        "windows-2022",
        "2026-11-30T10:00:00Z",
        "2026-11-30T10:00:20Z",
        "2026-11-30T10:09:00Z",
        steps=[
            {"name": "Configure", "conclusion": "success", "started_at": "2026-11-30T10:01:00Z", "completed_at": "2026-11-30T10:02:00Z"},
            {"name": "Compile", "conclusion": "success", "started_at": "2026-11-30T10:02:00Z", "completed_at": "2026-11-30T10:08:30Z"},
        ],
    ),
    job("the runners to measure", "ubuntu-24.04", "2026-11-30T09:59:00Z", "2026-11-30T09:59:02Z", "2026-11-30T09:59:20Z"),
    # A skipped job never had a machine: no runner, no start.
    {"name": "startup github macos 1", "labels": ["macos-26"], "runner_name": None, "created_at": "2026-11-30T10:00:00Z",
     "started_at": None, "completed_at": "2026-11-30T10:00:00Z", "steps": []},
]


def test_rows_from_jobs_times_and_classifies_each_job():
    rows = {r.job: r for r in bench.rows_from_jobs(1, 1, JOBS)}
    assert set(rows) == {
        "startup github linux 1",
        "startup github linux 2",
        "startup incredibuild linux 1",
        "compile github windows",
        "the runners to measure",
    }
    vendor = rows["startup incredibuild linux 1"]
    assert (vendor.kind, vendor.fleet, vendor.os, vendor.queue_s, vendor.run_s) == ("startup", "incredibuild", "linux", 150.0, 10.0)
    win = rows["compile github windows"]
    assert (win.kind, win.fleet, win.os, win.queue_s, win.compile_s) == ("compile", "github", "windows", 20.0, 390.0)
    assert rows["the runners to measure"].kind == "other"


def test_fleet_comes_from_the_group_or_the_label():
    assert bench._fleet({"runner_group_name": "incredibuild", "labels": ["x"]}) == "incredibuild"
    assert bench._fleet({"runner_group_name": "", "labels": ["incredibuild-windows-2022"]}) == "incredibuild"
    assert bench._fleet({"runner_group_name": "GitHub Actions", "labels": ["windows-2022"]}) == "github"


def test_percentile_is_a_measured_value():
    assert bench.percentile([5.0, 1.0, 3.0], 50) == 3.0
    assert bench.percentile([1.0, 2.0, 3.0, 4.0, 100.0], 95) == 100.0
    assert bench.percentile([7.0], 95) == 7.0
    with pytest.raises(ValueError):
        bench.percentile([], 95)


def test_summarize_groups_by_kind_fleet_os_and_attempt():
    rows = bench.rows_from_jobs(1, 1, JOBS) + bench.rows_from_jobs(1, 2, JOBS[:1])
    sums = {(s.kind, s.fleet, s.os, s.attempt): s for s in bench.summarize(rows)}
    assert set(sums) == {
        ("startup", "github", "linux", 1),
        ("startup", "incredibuild", "linux", 1),
        ("compile", "github", "windows", 1),
        ("startup", "github", "linux", 2),
    }
    linux = sums[("startup", "github", "linux", 1)]
    assert (linux.n, linux.queue_median_s, linux.queue_p95_s) == (2, 4.0, 5.0)
    assert sums[("compile", "github", "windows", 1)].compile_median_s == 390.0


def test_markdown_and_csv(tmp_path: Path):
    rows = bench.rows_from_jobs(1, 1, JOBS)
    table = bench.markdown(bench.summarize(rows))
    assert "| startup | incredibuild | linux | 1 | 1 | 150.0 | 150.0 |  |" in table
    out = tmp_path / "data" / "edge.csv"
    bench.write_csv(rows, out)
    with out.open(encoding="utf-8") as f:
        read = list(csv.DictReader(f))
    assert len(read) == len(rows) and read[0]["run_id"] == "1"
