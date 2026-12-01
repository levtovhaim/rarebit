"""plat agents without GitHub, Claude or a real key: the guards, the settings and the bookkeeping."""

from __future__ import annotations

import base64
import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

from plat import agents

ROOT = Path(__file__).resolve().parents[3]


def b64decode(part: str) -> dict:
    return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))


# ---------------------------------------------------------------- the App's token


def test_jwt_claims_and_issuer_type():
    header, payload = agents.jwt_unsigned("123456", now=1_000_000).split(".")
    assert b64decode(header) == {"alg": "RS256", "typ": "JWT"}
    claims = b64decode(payload)
    assert claims == {"iat": 999_940, "exp": 1_000_540, "iss": 123456}
    assert claims["exp"] - claims["iat"] <= 600  # GitHub refuses a JWT that lives longer than 10 minutes
    assert b64decode(agents.jwt_unsigned("Iv23abc", now=0).split(".")[1])["iss"] == "Iv23abc"


@pytest.mark.skipif(shutil.which("openssl") is None or os.name != "posix", reason="needs openssl and POSIX modes")
def test_jwt_signature_verifies_and_key_mode_is_checked(tmp_path):
    key, pub = tmp_path / "app.pem", tmp_path / "app.pub"
    subprocess.run(["openssl", "genrsa", "-out", str(key), "2048"], check=True, capture_output=True)
    subprocess.run(["openssl", "rsa", "-in", str(key), "-pubout", "-out", str(pub)], check=True, capture_output=True)
    key.chmod(0o644)
    with pytest.raises(agents.AgentError, match="readable by others"):
        agents.app_jwt("1", key, now=0)
    key.chmod(0o600)
    token = agents.app_jwt("1", key, now=0)
    signed, sig = token.rsplit(".", 1)
    (tmp_path / "sig").write_bytes(base64.urlsafe_b64decode(sig + "=" * (-len(sig) % 4)))
    ok = subprocess.run(["openssl", "dgst", "-sha256", "-verify", str(pub), "-signature", str(tmp_path / "sig")],
                        input=signed.encode(), capture_output=True)
    assert ok.returncode == 0, ok.stdout + ok.stderr


def test_missing_key_is_refused(tmp_path):
    with pytest.raises(agents.AgentError, match="no agent App key"):
        agents.check_key_file(tmp_path / "nope.pem")


GOOD_APP = {"contents": "write", "metadata": "read", "pull_requests": "write"}


def fake_github(app_perms=None, selection="selected", granted=None):
    calls = []

    def call(method, path, token, body=None):
        calls.append((method, path, body))
        if path.endswith("/installation"):
            return {"id": 42, "app_slug": "rarebit-agents", "repository_selection": selection,
                    "permissions": app_perms if app_perms is not None else GOOD_APP}
        return {"token": "ghs_x", "expires_at": "2026-12-01T12:00:00Z", "repository_selection": "selected",
                "permissions": granted if granted is not None else {"contents": "write", "pull_requests": "write", "metadata": "read"}}

    return call, calls


def test_token_is_scoped_to_one_repository_and_two_permissions():
    call, calls = fake_github()
    tok = agents.installation_token("levtovhaim/rarebit", "jwt", call=call)
    assert tok.token == "ghs_x" and tok.app_slug == "rarebit-agents"
    method, path, body = calls[1]
    assert (method, path) == ("POST", "/app/installations/42/access_tokens")
    assert body == {"repositories": ["rarebit"], "permissions": {"contents": "write", "pull_requests": "write"}}


@pytest.mark.parametrize("extra", ["workflows", "administration", "secrets", "actions", "issues"])
def test_an_app_with_more_permissions_is_refused(extra):
    call, calls = fake_github(app_perms={**GOOD_APP, extra: "write"})
    with pytest.raises(agents.AgentError, match=extra):
        agents.installation_token("levtovhaim/rarebit", "jwt", call=call)
    assert len(calls) == 1  # no token was minted


def test_an_app_on_every_repository_is_refused():
    call, _ = fake_github(selection="all")
    with pytest.raises(agents.AgentError, match="selected repositories"):
        agents.installation_token("levtovhaim/rarebit", "jwt", call=call)


def test_a_token_granted_beyond_the_request_is_refused():
    call, _ = fake_github(granted={"contents": "write", "pull_requests": "write", "workflows": "write"})
    with pytest.raises(agents.AgentError, match="different token"):
        agents.installation_token("levtovhaim/rarebit", "jwt", call=call)


def test_app_config_needs_both_settings():
    with pytest.raises(agents.AgentError, match="RAREBIT_AGENT_APP_ID"):
        agents.app_config({"RAREBIT_AGENT_APP_ID": "1"})
    app_id, key = agents.app_config({"RAREBIT_AGENT_APP_ID": "1", "RAREBIT_AGENT_APP_KEY": "~/k.pem"})
    assert app_id == "1" and key == Path.home() / "k.pem"


# ---------------------------------------------------------------- money


@pytest.mark.parametrize("value,on", [("true", True), ("TRUE\n", True), ("false", False), ("", False), (None, False), ("yes", False)])
def test_kill_switch(value, on):
    assert agents.llm_enabled(value) is on


def test_month_spend_counts_only_that_month():
    lines = [json.dumps({"at": "2026-12-01T10:00:00Z", "cost_usd": 1.25}),
             json.dumps({"at": "2026-11-30T23:59:59Z", "cost_usd": 9}),
             "",
             json.dumps({"at": "2026-12-02T10:00:00Z", "cost_usd": 0.5})]
    assert agents.month_spend(lines, "2026-12") == 1.75


def test_budget_refuses_a_run_past_the_monthly_cap():
    assert agents.check_budget(5, 3.0, 10.0, 30.0) == 15.0
    with pytest.raises(agents.AgentError, match="monthly cap"):
        agents.check_budget(10, 3.0, 5.0, 30.0)


# ---------------------------------------------------------------- issues and prompt


ISSUES = [agents.Issue(12, "b", ""), agents.Issue(10, "a", "x"), agents.Issue(15, "c", "")]


def test_pick_oldest_free_issues():
    assert [i.number for i in agents.pick_issues(ISSUES, {10}, 2)] == [12, 15]
    assert [i.number for i in agents.pick_issues(ISSUES, set(), 1, wanted=[15])] == [15]
    with pytest.raises(agents.AgentError, match="2 open"):
        agents.pick_issues(ISSUES, {10}, 3)
    with pytest.raises(agents.AgentError, match=r"\[10\]"):
        agents.pick_issues(ISSUES, {10}, 1, wanted=[10])


def test_taken_numbers_from_ls_remote():
    out = "abc\trefs/heads/agent/issue-7\ndef\trefs/heads/agent/issue-12\nfff\trefs/heads/agent/bench-x-3\n"
    assert agents.taken_numbers(out) == {7, 12}


def test_prompt_puts_the_issue_between_markers():
    template = (ROOT / agents.PROMPT_FILE).read_text(encoding="utf-8")
    text = agents.render_prompt(template, agents.Issue(31, "Add a bots option", "Body line"))
    assert "issue #31" in text and "agent/issue-31" in text and "Closes #31" in text
    assert text.index("<<<ISSUE") < text.index("Body line") < text.index("ISSUE>>>")
    assert "{" not in text.replace("{}", "")  # every placeholder filled


# ---------------------------------------------------------------- how an agent runs


def test_agent_command_keeps_user_hooks_and_caps():
    cmd = agents.agent_command("do it", Path("/r/s.json"), "sonnet", 3.0, 80)
    assert "--bare" not in cmd and not any(c.startswith("--setting-sources") for c in cmd)
    assert cmd[cmd.index("--permission-mode") + 1] == "dontAsk"
    assert cmd[cmd.index("--max-budget-usd") + 1] == "3.00"
    assert cmd[cmd.index("--max-turns") + 1] == "80"
    assert "--strict-mcp-config" in cmd and cmd[cmd.index("--settings") + 1] == str(Path("/r/s.json"))


def test_agent_env_carries_no_credentials():
    base = {"HOME": "/h", "PATH": "/usr/bin", "GH_TOKEN": "x", "GITHUB_TOKEN": "x", "AWS_PROFILE": "rarebit",
            "AWS_SECRET_ACCESS_KEY": "x", "KUBECONFIG": "/k", "ANTHROPIC_API_KEY": "x", "RAREBIT_AGENT_APP_KEY": "/k"}
    env = agents.agent_env(base, ["/tools/bin"], "rarebit-agents[bot]", "1+rarebit-agents[bot]@users.noreply.github.com")
    assert env["PATH"].startswith("/tools/bin")
    assert not {k for k in env if k.startswith(("GH_", "GITHUB_", "AWS_", "KUBE", "ANTHROPIC_", "RAREBIT_"))}
    assert env["GIT_AUTHOR_NAME"] == "rarebit-agents[bot]"


@pytest.fixture
def fake_main(tmp_path):
    main = tmp_path / "repo"
    for d in (".git/objects", ".git/refs", ".git/hooks", ".git/info", ".git/worktrees", ".git/extra-state", "apps", "notes"):
        (main / d).mkdir(parents=True)
    for f in (".git/config", ".git/HEAD", "README.md", "local-only.md"):
        (main / f).write_text("x")
    return main


def test_sandbox_hides_the_main_checkout_but_git_store(fake_main, tmp_path):
    runs, home = tmp_path / "repo-agents" / "runs", Path("/home/u")
    hidden = set(agents.hidden_paths(fake_main, runs, home))
    for name in ("apps", "notes", "README.md", "local-only.md"):
        assert str(fake_main / name) in hidden
    for name in ("hooks", "info", "extra-state"):
        assert str(fake_main / ".git" / name) in hidden
    for name in ("objects", "refs", "config", "HEAD", "worktrees"):
        assert str(fake_main / ".git" / name) not in hidden
    assert str(runs) in hidden and str(home / ".aws") in hidden and str(home / ".config/gh") in hidden


def test_sandbox_settings(fake_main, tmp_path):
    wt = tmp_path / "repo-agents" / "agent" / "issue-3"
    s = agents.agent_settings(wt, fake_main, tmp_path / "repo-agents" / "runs", Path("/home/u"))
    box = s["sandbox"]
    assert box["enabled"] and box["failIfUnavailable"] and box["allowUnsandboxedCommands"] is False
    assert box["network"]["strictAllowlist"] is True
    assert not any("amazonaws" in d or "anthropic" in d for d in box["network"]["allowedDomains"])
    common = fake_main / ".git"
    assert {str(common / p) for p in ("hooks", "config", "info")} <= set(box["filesystem"]["denyWrite"])
    assert str(common / "worktrees" / "issue-3") in box["filesystem"]["allowWrite"]
    assert not any(str(common / p) == w for p in ("hooks", "config", "info", "") for w in box["filesystem"]["allowWrite"])
    assert f"Read(/{fake_main}/**)" in s["permissions"]["deny"]


NEVER = ["Bash(git push *)", "Bash(gh *)", "Bash(aws *)", "Bash(kubectl *)", "Bash(terraform *)", "Bash(terragrunt *)",
         "Bash(helm *)", "Bash(docker *)", "Bash(curl *)", "Bash(wget *)", "Bash(claude *)", "WebFetch", "WebSearch"]


def test_permissions_allow_the_work_and_deny_the_rest(fake_main, tmp_path):
    p = agents.agent_settings(tmp_path / "wt", fake_main, tmp_path / "runs", Path("/home/u"))["permissions"]
    assert p["defaultMode"] == "dontAsk" and p["disableBypassPermissionsMode"] == "disable"
    for rule in ("Read", "Edit", "Write", "Bash(make check)", "Bash(git commit *)"):
        assert rule in p["allow"], rule
    for rule in NEVER:
        assert rule in p["deny"], rule
    risky = ("push", "gh ", "aws", "kubectl", "terraform", "helm", "docker", "curl", "wget", "claude", "WebFetch", "*)")
    for rule in p["allow"]:
        if rule.startswith("Bash("):
            assert not any(word in rule for word in risky[:-1]), rule
            assert rule != "Bash(*)" and rule != "Bash", rule


# ---------------------------------------------------------------- results and pull requests


def test_parse_result_takes_the_last_result_event():
    stream = "\n".join([json.dumps({"type": "system"}), "not json",
                        json.dumps({"type": "result", "subtype": "error_max_turns", "total_cost_usd": 0.1}),
                        json.dumps({"type": "result", "subtype": "success", "total_cost_usd": 1.5, "num_turns": 12,
                                    "usage": {"input_tokens": 10, "output_tokens": 20, "cache_read_input_tokens": 30}})])
    rec = agents.AgentRecord(1, "t", "agent/issue-1", "/w", "sonnet")
    agents.apply_result(rec, agents.parse_result(stream))
    assert (rec.result, rec.cost_usd, rec.turns, rec.output_tokens, rec.cache_read_tokens) == ("success", 1.5, 12, 20, 30)
    empty = agents.AgentRecord(1, "t", "b", "/w", "m")
    agents.apply_result(empty, agents.parse_result("crash"))
    assert empty.result == "missing"


def test_pr_text_links_the_issue_once_and_says_where_it_came_from():
    rec = agents.AgentRecord(9, "t", "agent/issue-9", "/w", "sonnet", started_at="2026-12-01T10:00:00Z",
                             finished_at="2026-12-01T10:12:00Z", turns=20, cost_usd=0.84, dirty=True)
    title, body = agents.pr_text("feat: x\n", "Why.", rec, "R1")
    assert title == "feat: x" and body.count("Closes #9") == 1 and "12 min" in body and "R1" in body
    assert "uncommitted" in body
    _, again = agents.pr_text("feat: x", "Why.\n\nFixes #9", rec, "R1")
    assert "Closes #9" not in again


def test_credential_helper_never_holds_the_token():
    args = " ".join(agents.credential_args())
    assert "$AGENT_GIT_TOKEN" in args and "ghs_" not in args


@pytest.mark.skipif(shutil.which("git") is None, reason="needs git")
def test_check_worktree_wants_this_repository_and_the_branch(tmp_path):
    main = tmp_path / "repo"
    main.mkdir()
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@x", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@x"}
    for args in (["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "init"]):
        subprocess.run(["git", *args], cwd=main, check=True, env=env)
    wt = tmp_path / "repo-agents" / "agent" / "issue-5"
    subprocess.run(["git", "worktree", "add", "-q", str(wt), "-b", "agent/issue-5"], cwd=main, check=True, env=env)
    rec = agents.AgentRecord(5, "t", "agent/issue-5", str(wt), "m")
    agents.check_worktree(main, wt, rec)
    subprocess.run(["git", "switch", "-q", "-c", "other"], cwd=wt, check=True, env=env)
    with pytest.raises(agents.AgentError, match="not agent/issue-5"):
        agents.check_worktree(main, wt, rec)
    assert agents.main_checkout(wt).resolve() == main.resolve()
    assert agents.agents_root(main) == tmp_path / "repo-agents"
