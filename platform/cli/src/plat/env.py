"""plat env, status and doctor: prod's lifecycle around platform/env.sh (ADR 0049).

env.sh does the work, in the order docs/runbooks/eks.md explains; plat adds the cost prompt before `up`, the
checks `doctor` runs, and the state `status` reads. The pure functions are tested without AWS or a cluster;
`run` and `probe` are the only calls out.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tomllib
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path

# What prod costs while it's up (docs/cost.md), shown before `up` asks
COST_PER_HOUR = 0.37
# The nightly teardown's schedule (.github/workflows/teardown.yml), for `status`
TEARDOWN_UTC = (21, 17)

# The tools env.sh and the runbook need, and the name mise pins each under in .mise.toml
TOOLS = {
    "aws": "aws-cli",
    "terraform": "terraform",
    "terragrunt": "terragrunt",
    "kubectl": "kubectl",
    "helm": "helm",
    "gh": "cli",  # aqua:cli/cli
    "jq": "jq",
    "yq": "yq",
}
VERSION_ARGS = {
    "aws": ["--version"],
    "terraform": ["version"],
    "terragrunt": ["--version"],
    "kubectl": ["version", "--client"],
    "helm": ["version", "--short"],
    "gh": ["--version"],
    "jq": ["--version"],
    "yq": ["--version"],
}


def env_command(action: str, yes: bool) -> list[str]:
    """The env.sh call for an action: up, down or status (status never takes --yes)."""
    if action not in ("up", "down", "status"):
        raise ValueError(f"unknown action {action!r}")
    cmd = ["bash", "platform/env.sh", action]
    if yes and action != "status":
        cmd.append("--yes")
    return cmd


def pinned_versions(mise_toml: Path) -> dict[str, str]:
    """The [tools] pins in .mise.toml, by the tool's name without its backend (aqua:, pipx:)."""
    with mise_toml.open("rb") as f:
        tools = tomllib.load(f).get("tools", {})
    pins = {}
    for name, value in tools.items():
        if isinstance(value, dict):
            value = value.get("version", "")
        # aqua:cli/cli and aqua:mikefarah/yq go by their last part: cli, yq
        pins[name.split(":")[-1].split("/")[-1]] = str(value)
    return pins


def version_in(output: str) -> str | None:
    """The first version number a tool prints (v1.2.3, 1.2.3, jq-1.8.2)."""
    m = re.search(r"(\d+\.\d+(?:\.\d+)?)", output)
    return m.group(1) if m else None


def keep_alive(value: str | None, now: datetime) -> tuple[bool, str]:
    """Whether KEEP_ALIVE_UNTIL keeps prod up tonight, and why, as teardown.yml reads it."""
    if not value:
        return False, "KEEP_ALIVE_UNTIL isn't set: the nightly teardown takes prod down"
    try:
        until = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return False, f"KEEP_ALIVE_UNTIL ({value}) isn't a date and time: the nightly teardown takes prod down"
    if until.tzinfo is None:
        until = until.replace(tzinfo=UTC)
    if now < until:
        return True, f"KEEP_ALIVE_UNTIL is {until.isoformat()}: the nightly teardown skips prod until then"
    return False, f"KEEP_ALIVE_UNTIL ({until.isoformat()}) has passed: the nightly teardown takes prod down"


def next_teardown(now: datetime) -> datetime:
    """The next run of the nightly teardown after now."""
    hour, minute = TEARDOWN_UTC
    at = now.astimezone(UTC).replace(hour=hour, minute=minute, second=0, microsecond=0)
    if at <= now:
        at += timedelta(days=1)
    return at


def nightly_teardown(aws_enabled: str | None, keep: str | None, now: datetime) -> str:
    """What happens to prod tonight. teardown.yml does nothing unless AWS_ENABLED is exactly true (ADR 0186)."""
    if aws_enabled != "true":
        return "off: AWS_ENABLED isn't true. Nothing takes prod down but plat env down"
    return f"next at {next_teardown(now):%Y-%m-%d %H:%M} UTC. {keep_alive(keep, now)[1]}"


@dataclass(frozen=True)
class Check:
    """One line of `plat doctor`."""

    name: str
    ok: bool
    detail: str


def check_tool(tool: str, pinned: str | None, found: str | None, on_path: bool) -> Check:
    if not on_path:
        return Check(tool, False, "not on PATH: run plat from WSL, in the repo, after mise install")
    if pinned is None:
        return Check(tool, True, f"{found or '?'} (not pinned in .mise.toml)")
    if found is None:
        return Check(tool, False, f"couldn't read its version (pinned {pinned})")
    if found != pinned and not pinned.startswith(found) and not found.startswith(pinned):
        return Check(tool, False, f"{found}, but .mise.toml pins {pinned}: mise install")
    return Check(tool, True, found)


def check_account(found: str | None, wanted: str | None) -> Check:
    if not wanted or not re.fullmatch(r"\d{12}", wanted):
        return Check("AWS account", False, "RAREBIT_AWS_ACCOUNT_ID isn't set (.mise.local.toml)")
    if found is None:
        return Check("AWS account", False, "not logged in: aws login --profile rarebit")
    if found != wanted:
        return Check("AWS account", False, "logged in to another account than the project's")
    return Check("AWS account", True, "the project's")


def check_admin_cidr(found_ip: str | None, configured: str | None) -> Check:
    if not configured:
        return Check("API address", False, "RAREBIT_ADMIN_CIDR isn't set (.mise.local.toml)")
    if found_ip is None:
        return Check("API address", False, "couldn't read your public address")
    if configured != f"{found_ip}/32":
        return Check("API address", False, "RAREBIT_ADMIN_CIDR isn't your address any more: set it again, then apply eks")
    return Check("API address", True, "RAREBIT_ADMIN_CIDR is your address")


def check_teardown_environment(policy: str | None, branches: str | None) -> Check:
    """The GitHub environment teardown must admit main only: the teardown role trusts any job in it (ADR 0075)."""
    name = "teardown env"
    if policy is None:
        return Check(name, False, "the GitHub environment teardown doesn't exist, or gh can't read it (docs/runbooks/eks.md, step 0)")
    try:
        p = json.loads(policy) or {}
        names = json.loads(branches) if branches else []
    except json.JSONDecodeError:
        return Check(name, False, "couldn't read its deployment rule")
    if not p.get("custom_branch_policies") or p.get("protected_branches") or names != ["main"]:
        return Check(name, False, "its deployment rule must admit the branch main only (docs/runbooks/eks.md, step 0)")
    return Check(name, True, "deploys from main only")


# --- calls out -------------------------------------------------------------------------------------------


def run(cmd: list[str], cwd: Path) -> int:
    """Runs a command in the foreground, its output straight to the terminal."""
    return subprocess.run(cmd, cwd=cwd, check=False).returncode


def probe(cmd: list[str], cwd: Path | None = None, timeout: int = 20) -> str | None:
    """A read-only command's output, or None when it fails or isn't there."""
    try:
        out = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return out.stdout.strip() if out.returncode == 0 else None


def doctor_checks(root: Path) -> list[Check]:
    pins = pinned_versions(root / ".mise.toml")
    checks = []
    for tool, mise_name in TOOLS.items():
        path = shutil.which(tool)
        found = version_in(probe([tool, *VERSION_ARGS[tool]]) or "") if path else None
        checks.append(check_tool(tool, pins.get(mise_name), found, path is not None))
    account = probe(["aws", "sts", "get-caller-identity", "--query", "Account", "--output", "text"])
    checks.append(check_account(account, os.environ.get("RAREBIT_AWS_ACCOUNT_ID")))
    ip = probe(["curl", "-fsS", "--max-time", "5", "https://checkip.amazonaws.com"])
    checks.append(check_admin_cidr(ip, os.environ.get("RAREBIT_ADMIN_CIDR")))
    gh = probe(["gh", "auth", "status"])
    checks.append(Check("GitHub login", gh is not None, "gh is logged in" if gh is not None else "gh auth login"))
    repo = "repos/levtovhaim/rarebit/environments/teardown"
    policy = probe(["gh", "api", repo, "--jq", ".deployment_branch_policy"], cwd=root)
    branches = probe(["gh", "api", f"{repo}/deployment-branch-policies", "--jq", "[.branch_policies[].name]"], cwd=root)
    checks.append(check_teardown_environment(policy, branches))
    return checks
