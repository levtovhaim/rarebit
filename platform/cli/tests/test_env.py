"""plat env, status and doctor, without AWS or a cluster: what they'd run, and how they read what they find."""

from __future__ import annotations

from datetime import UTC, datetime
from pathlib import Path

import pytest
from typer.testing import CliRunner

from plat import cli
from plat import env


def test_env_command_passes_yes_to_up_and_down_only():
    assert env.env_command("up", False) == ["bash", "platform/env.sh", "up"]
    assert env.env_command("up", True) == ["bash", "platform/env.sh", "up", "--yes"]
    assert env.env_command("down", True) == ["bash", "platform/env.sh", "down", "--yes"]
    assert env.env_command("status", True) == ["bash", "platform/env.sh", "status"]


def test_env_command_refuses_anything_else():
    with pytest.raises(ValueError):
        env.env_command("destroy", True)


def test_pinned_versions_reads_the_repos_own_mise_toml():
    root = Path(__file__).resolve().parents[3]
    pins = env.pinned_versions(root / ".mise.toml")
    # every tool plat doctor checks is pinned there
    assert set(env.TOOLS.values()) <= set(pins)


def test_pinned_versions_drops_the_backend(tmp_path):
    f = tmp_path / ".mise.toml"
    f.write_text('[tools]\nterraform = "1.17.2"\n"aqua:cli/cli" = "2.104.0"\n"aqua:mikefarah/yq" = "4.54.3"\n')
    assert env.pinned_versions(f) == {"terraform": "1.17.2", "cli": "2.104.0", "yq": "4.54.3"}


@pytest.mark.parametrize(
    "output,version",
    [
        ("Terraform v1.17.2\non linux_amd64", "1.17.2"),
        ("aws-cli/2.40.4 Python/3.13.9 Linux/6.6", "2.40.4"),
        ("jq-1.8.2", "1.8.2"),
        ("Client Version: v1.37.2\nKustomize Version: v5.7.1", "1.37.2"),
        ("yq (https://github.com/mikefarah/yq/) version v4.54.3", "4.54.3"),
        ("v4.3.2+g8346aaa", "4.3.2"),
        ("no version here", None),
    ],
)
def test_version_in(output, version):
    assert env.version_in(output) == version


NOW = datetime(2026, 11, 30, 18, 0, tzinfo=UTC)


@pytest.mark.parametrize(
    "value,keeps",
    [
        (None, False),
        ("", False),
        ("2026-12-01T18:00Z", True),
        ("2026-12-01T18:00:00+00:00", True),
        ("2026-12-01T18:00", True),  # no zone: UTC, as teardown.yml's date -u reads it
        ("2026-11-30T17:00Z", False),
        ("tomorrow", False),  # not a date: the teardown runs, as teardown.yml does
    ],
)
def test_keep_alive(value, keeps):
    assert env.keep_alive(value, NOW)[0] is keeps


@pytest.mark.parametrize("value", [None, "", "false", "True", "TRUE", "1", "true "])
def test_no_teardown_is_promised_while_aws_is_off(value):
    line = env.nightly_teardown(value, None, NOW)
    assert line.startswith("off: ")
    assert "21:17" not in line


def test_the_teardown_is_announced_while_aws_is_on():
    assert env.nightly_teardown("true", None, NOW).startswith("next at 2026-11-30 21:17 UTC. ")
    assert "skips prod" in env.nightly_teardown("true", "2026-12-01T18:00Z", NOW)


def test_next_teardown_today_or_tomorrow():
    assert env.next_teardown(datetime(2026, 11, 30, 12, 0, tzinfo=UTC)) == datetime(2026, 11, 30, 21, 17, tzinfo=UTC)
    assert env.next_teardown(datetime(2026, 11, 30, 22, 0, tzinfo=UTC)) == datetime(2026, 12, 1, 21, 17, tzinfo=UTC)
    assert env.next_teardown(datetime(2026, 12, 31, 23, 0, tzinfo=UTC)) == datetime(2027, 1, 1, 21, 17, tzinfo=UTC)


def test_check_tool():
    assert not env.check_tool("kubectl", "1.37.2", None, False).ok
    assert env.check_tool("kubectl", "1.37.2", "1.37.2", True).ok
    assert not env.check_tool("kubectl", "1.37.2", "1.36.0", True).ok
    assert env.check_tool("aws", "2.40.4", "2.40.4", True).ok
    assert not env.check_tool("helm", "4.3.2", None, True).ok


def test_check_account_never_prints_the_account():
    c = env.check_account("111111111111", "222222222222")
    assert not c.ok and "111111111111" not in c.detail and "222222222222" not in c.detail
    assert env.check_account("222222222222", "222222222222").ok
    assert not env.check_account(None, "222222222222").ok
    assert not env.check_account("222222222222", "").ok


def test_check_admin_cidr_never_prints_the_address():
    c = env.check_admin_cidr("198.51.100.7", "203.0.113.9/32")
    assert not c.ok and "198.51.100.7" not in c.detail and "203.0.113.9" not in c.detail
    assert env.check_admin_cidr("198.51.100.7", "198.51.100.7/32").ok
    assert not env.check_admin_cidr(None, "198.51.100.7/32").ok


@pytest.mark.parametrize(
    "policy,branches,ok",
    [
        ('{"protected_branches":false,"custom_branch_policies":true}', '["main"]', True),
        (None, None, False),  # no environment: GitHub would make one, unprotected, on the first run
        ("null", "[]", False),  # an environment with no deployment rule
        ('{"protected_branches":false,"custom_branch_policies":true}', '["main","ci/*"]', False),
        ('{"protected_branches":true,"custom_branch_policies":false}', "[]", False),
    ],
)
def test_check_teardown_environment(policy, branches, ok):
    assert env.check_teardown_environment(policy, branches).ok is ok


def test_env_up_asks_before_it_runs(monkeypatch, tmp_path):
    calls = []
    monkeypatch.setattr(env, "run", lambda cmd, cwd: calls.append(cmd) or 0)
    monkeypatch.setattr(cli.bench_lib, "repo_root", lambda: tmp_path)
    result = CliRunner().invoke(cli.app, ["env", "up"], input="n\n")
    assert result.exit_code != 0 and calls == []
    result = CliRunner().invoke(cli.app, ["env", "up"], input="y\n")
    assert result.exit_code == 0 and calls == [["bash", "platform/env.sh", "up"]]


def test_env_down_passes_yes_and_the_exit_code(monkeypatch, tmp_path):
    calls = []
    monkeypatch.setattr(env, "run", lambda cmd, cwd: calls.append(cmd) or 2)
    monkeypatch.setattr(cli.bench_lib, "repo_root", lambda: tmp_path)
    result = CliRunner().invoke(cli.app, ["env", "down", "--yes"])
    assert result.exit_code == 2 and calls == [["bash", "platform/env.sh", "down", "--yes"]]


def test_doctor_exits_1_when_a_check_fails(monkeypatch, tmp_path):
    monkeypatch.setattr(cli.bench_lib, "repo_root", lambda: tmp_path)
    monkeypatch.setattr(env, "doctor_checks", lambda root: [env.Check("aws", True, "2.40.4"), env.Check("kubectl", False, "x")])
    result = CliRunner().invoke(cli.app, ["doctor"])
    assert result.exit_code == 1 and "FAIL  kubectl" in result.output
    monkeypatch.setattr(env, "doctor_checks", lambda root: [env.Check("aws", True, "2.40.4")])
    assert CliRunner().invoke(cli.app, ["doctor"]).exit_code == 0
