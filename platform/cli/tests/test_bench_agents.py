"""plat bench agents without GitHub: jobs in, rows and burst sums out."""

from __future__ import annotations

import json
import shutil
import subprocess
from datetime import UTC, datetime
from pathlib import Path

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
        job("skipped", T(0, 10), T(0, 10), T(0, 10), runner="", conclusion="skipped"),
    ]
    pr2 = [
        job("lint", T(0, 12), T(1, 0), T(4, 0), conclusion="failure"),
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
    assert s.max_running_github == 2  # the two lint jobs
    assert s.jobs_failed == 1  # the second lint; a failed ci-ok is not counted again
    assert bench_agents.markdown([s]).endswith("| 3 (2 / 1) | 3 | 1 | 0 |")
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


# ---------------------------------------------------------------- stand-ins

REPO_ROOT = Path(__file__).resolve().parents[3]


@pytest.mark.parametrize("path, text, want_tail", [
    ("apps/game/src/config.ts", "export const a = 1;\n", "// tag\n"),
    ("apps/web/src/App.tsx", "x\n", "// tag\n"),
    ("apps/validator/internal/server/server.go", "package server\n", "// tag\n"),
    ("native/x/tests/t.cpp", "int x;", "// tag\n"),  # no final newline: the same result
    ("deploy/platform/dashboards/d.yaml", "a: 1\n", "# tag\n"),
    ("apps/game/README.md", "# Game\n", "<!-- tag -->\n"),
])
def test_stand_in_edit_appends_one_comment_line(path, text, want_tail):
    new = bench_agents.stand_in_edit(path, text, "tag")
    assert new == text.rstrip("\n") + "\n\n" + want_tail


@pytest.mark.skipif(shutil.which("gofmt") is None, reason="needs gofmt (make cli runs with the mise tools)")
def test_the_go_stand_in_stays_gofmt_clean(tmp_path):
    (_, _, path), = [s for s in bench_agents.STAND_INS if s[2].endswith(".go")]
    edited = tmp_path / "x.go"
    edited.write_text(bench_agents.stand_in_edit(path, (REPO_ROOT / path).read_text(encoding="utf-8"), "tag"),
                      encoding="utf-8")
    assert subprocess.run(["gofmt", "-l", str(edited)], capture_output=True, text=True, check=True).stdout == ""


def test_stand_in_edit_keeps_json_equal():
    text = '{\n  "id": "plant",\n  "name": "x"\n}\n'
    new = bench_agents.stand_in_edit("data/categories/plant.json", text, "tag")
    assert new != text and json.loads(new) == json.loads(text) and new.count('":  "') == 1


def test_stand_in_edit_refuses_what_it_cant_edit_safely():
    with pytest.raises(agents.AgentError):
        bench_agents.stand_in_edit("Makefile", "all:\n", "tag")
    with pytest.raises(agents.AgentError):
        bench_agents.stand_in_edit("data/categories/x.json", "[]\n", "tag")


def test_every_stand_in_is_a_real_unprotected_file_with_an_edit():
    issues = [issue for issue, _, _ in bench_agents.STAND_INS]
    assert issues == sorted(set(issues)) and len(issues) == 10
    for _, _, path in bench_agents.STAND_INS:
        assert (REPO_ROOT / path).is_file(), path
        assert not agents.protected(path), path  # stand-ins touch only what an agent may
        text = (REPO_ROOT / path).read_text(encoding="utf-8")
        assert bench_agents.stand_in_edit(path, text, "tag") != text


def _git(cwd, *args, env=None):
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout.strip()


def test_stand_ins_are_commits_on_main_that_change_one_file(tmp_path):
    work, mirror = tmp_path / "w", tmp_path / "m.git"
    (work / "a" / "b").mkdir(parents=True)
    (work / "a" / "b" / "f.ts").write_text("export const x = 1;\n", encoding="utf-8")
    (work / "a" / "g.md").write_text("# שלום\n", encoding="utf-8")
    env = agents.git_env({"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                          "GIT_COMMITTER_EMAIL": "t@t"})
    _git(tmp_path, "init", "-q", "-b", "main", str(work), env=env)
    _git(work, "add", ".", env=env)
    _git(work, "commit", "-qm", "init", env=env)
    _git(tmp_path, "clone", "-q", "--bare", str(work), str(mirror), env=env)
    main = _git(mirror, "rev-parse", "main")
    table = ((7, "one", "a/b/f.ts"), (8, "two", "a/g.md"))
    bot = ("rarebit-agents[bot]", "1+rarebit-agents[bot]@users.noreply.github.com")

    picked = bench_agents.stand_ins(mirror, 2, "si-x", bot, table)

    assert [p["issue"] for p in picked] == [7, 8]
    for p, (_, _, path) in zip(picked, table):
        assert _git(mirror, "rev-parse", f"{p['sha']}^") == main
        assert _git(mirror, "diff", "--name-only", main, p["sha"]).splitlines() == [path]
        assert _git(mirror, "log", "-1", "--format=%an|%ae|%cn|%ce", p["sha"]) == "|".join(bot * 2)
        assert "#" not in _git(mirror, "log", "-1", "--format=%B", p["sha"]) and "#" not in p["lead"]
    assert _git(mirror, "show", f"{picked[1]['sha']}:a/g.md").startswith("# שלום\n\n<!-- ")
    assert _git(mirror, "rev-parse", "main") == main  # main itself is untouched
    with pytest.raises(agents.AgentError):
        bench_agents.stand_ins(mirror, 3, "si-x", bot, table)


def test_a_job_no_runner_took_is_recorded_as_one_long_wait():
    macos = job("native (macos)", T(0, 30), T(0, 30), T(15, 31), label="macos-26", runner="", conclusion="cancelled")
    rows = burst_rows() + bench_agents.rows_from_run("github-b2-x", "github", 2, 102, T(0, 2), 9002, [macos])
    m = next(r for r in rows if r.job == "native (macos)")
    assert (m.fleet, m.queue_s, m.run_s, m.started_at) == ("none", 901.0, 0.0, "")
    (s,) = bench_agents.summarize(rows)
    assert s.jobs_without_machine == 1 and s.queue_max_s == 901.0
    assert s.max_running == 3  # it never ran


def test_remeasure_reads_every_run_again(monkeypatch, tmp_path):
    old = bench_agents.rows_from_run("x", "github", 1, 7, T(0, 0), 55, [job("lint", T(0, 1), T(0, 2), T(1, 0))])
    monkeypatch.setattr(bench_agents, "gh_api", lambda path: {"run_attempt": 2})
    seen = []

    def jobs(path, key):
        seen.append(path)
        return [job("lint", T(0, 1), T(0, 2), T(1, 0)),
                job("native (macos)", T(0, 1), T(0, 1), T(15, 1), label="macos-26", runner="", conclusion="cancelled")]

    monkeypatch.setattr(bench_agents.bench_lib, "_gh_all", jobs)
    new = bench_agents.remeasure("o/r", old + old)  # the same run twice is read once
    assert seen == ["repos/o/r/actions/runs/55/attempts/2/jobs?per_page=100"]
    assert [r.fleet for r in new] == ["github", "none"]
    path = tmp_path / "rows.csv"
    bench_agents.append_csv(old, path)
    bench_agents.write_csv(new, path)
    assert bench_agents.read_csv(path) == new


def test_a_read_that_fails_once_is_read_again():
    calls = []

    def flaky():
        calls.append(1)
        if len(calls) == 1:
            raise subprocess.CalledProcessError(1, ["gh"])
        return [{"ok": True}]

    assert bench_agents._with_retries(flaky, wait_s=0) == [{"ok": True}] and len(calls) == 2
    with pytest.raises(subprocess.CalledProcessError):
        bench_agents._with_retries(lambda: (_ for _ in ()).throw(subprocess.CalledProcessError(1, ["gh"])), wait_s=0)
