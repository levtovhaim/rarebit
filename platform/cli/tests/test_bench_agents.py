"""plat bench agents without GitHub: jobs in, rows and burst sums out."""

from __future__ import annotations

from datetime import UTC, datetime

import pytest

from plat import agents, bench_agents


def job(name, created, started, completed, label="ubuntu-24.04", group="GitHub Actions", runner="GitHub Actions 3", conclusion="success"):
    return {"name": name, "labels": [label], "runner_group_name": group, "runner_name": runner,
            "created_at": created, "started_at": started, "completed_at": completed, "conclusion": conclusion}


T = "2026-12-01T10:{:02d}:{:02d}Z".format


def burst_rows():
    pr1 = [
        job("lint", T(0, 10), T(0, 15), T(3, 0)),
        job("validator", T(0, 10), T(2, 40), T(6, 0), label="incredibuild-ubuntu-2404", group="incredibuild", runner="Incredibuild-run-1"),
        job("ci-ok", T(6, 5), T(6, 8), T(6, 20)),
        job("skipped", T(0, 10), None, None, runner=""),
    ]
    pr2 = [
        job("lint", T(0, 12), T(1, 0), T(4, 0)),
        job("ci-ok", T(4, 5), T(4, 6), T(4, 30), conclusion="failure"),
    ]
    rows = bench_agents.rows_from_run("github-b2-x", "github", 2, 101, T(0, 0), 9001, pr1)
    rows += bench_agents.rows_from_run("github-b2-x", "github", 2, 102, T(0, 2), 9002, pr2)
    return rows


def test_rows_skip_jobs_without_a_machine_and_tag_the_fleet():
    rows = burst_rows()
    assert len(rows) == 5
    v = next(r for r in rows if r.job == "validator")
    assert (v.fleet, v.queue_s, v.run_s) == ("incredibuild", 150.0, 200.0)


@pytest.mark.parametrize(
    "intervals,want",
    [
        ([], 0),
        ([(T(0, 0), T(1, 0)), (T(1, 0), T(2, 0))], 1),  # touching: one ends as the next starts
        ([(T(0, 0), T(2, 0)), (T(1, 0), T(3, 0)), (T(1, 30), T(1, 40))], 3),
        ([(T(0, 0), T(5, 0)), (T(1, 0), T(2, 0)), (T(3, 0), T(4, 0))], 2),
    ],
)
def test_max_overlap(intervals, want):
    assert bench_agents.max_overlap(intervals) == want


def test_summary_of_a_burst():
    (s,) = bench_agents.summarize(burst_rows())
    assert (s.runner_fleet, s.burst, s.prs, s.jobs, s.ci_ok_passed) == ("github", 2, 2, 5, 1)
    assert s.makespan_s == 6 * 60 + 20  # first PR opened 10:00:00, last ci-ok done 10:06:20
    assert s.pr_to_ci_ok_max_s == 380 and s.pr_to_ci_ok_median_s == (380 + 268) / 2
    assert s.queue_max_s == 150 and s.max_running_incredibuild == 1
    assert s.max_running == 3  # lint 1, lint 2 and the validator, 10:02:40 - 10:03:00
    assert "| github | 2 | 5 | 1/2 |" in bench_agents.markdown([s])


def test_csv_round_trip(tmp_path):
    path = tmp_path / "d" / "rows.csv"
    rows = burst_rows()
    bench_agents.append_csv(rows[:2], path)
    bench_agents.append_csv(rows[2:], path)
    assert bench_agents.read_csv(path) == rows
    assert path.read_text().count("bench_id") == 1  # one header


def test_pick_commits_needs_enough_agents():
    manifest = {"run_id": "R", "agents": [{"issue": 1, "sha": "a", "pr": 5}, {"issue": 2, "sha": "", "pr": None},
                                          {"issue": 3, "sha": "c", "pr": 7}]}
    assert [a["issue"] for a in bench_agents.pick_commits(manifest, 2)] == [1, 3]
    with pytest.raises(agents.AgentError, match="needs 3"):
        bench_agents.pick_commits(manifest, 3)


def test_replay_names():
    assert bench_agents.bench_id_for("incredibuild", 5, datetime(2026, 12, 1, 9, 5, 7, tzinfo=UTC)) == "incredibuild-b5-1201T090507"
    assert bench_agents.replay_branch("github-b1-x", 44) == "agent/bench-github-b1-x-44"
