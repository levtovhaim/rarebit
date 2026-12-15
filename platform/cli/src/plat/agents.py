"""plat agents: many headless Claude Code agents at once, one issue each (ADRs 0090-0092).

Layout, in the Linux home (RAREBIT_AGENTS_HOME, default ~/.local/share/rarebit-agents), never under the
operator's checkout:
  mirror.git            a bare clone of main that plat owns: agents clone from it, plat pushes from it
  tools/                .mise.toml from main, trusted, for the tool paths (an agent's copy is never trusted)
  work/<run>/issue-N/   each agent's own clone, on branch agent/issue-N
  cache/<run>/issue-N/  each agent's own package and pre-commit caches
  runs/<run>/           the run's record, each session's log and each agent's settings

Each agent runs under a permission allowlist and Claude Code's OS sandbox (`agent_settings`), sees no
Windows drive and holds no GitHub credential: it edits, tests and commits. plat then fetches its branch
into the mirror, checks every commit (based on main, made by the agent, no protected path, no secret),
and pushes and opens the pull request as the agent GitHub App, with a token that lives at most an hour,
is scoped to this repository and to contents + pull requests, and is revoked right after.

Money (CLAUDE.md, LLM use; ADR 0114): the repository variable LLM_ENABLED is the kill switch, read before
a run and again every 30 s while it runs (off stops every session), every agent gets a dollar cap
(--max-budget-usd) and a turn cap, and a ledger refuses a run that would pass the monthly cap. A session
that ends without reporting its cost is charged its whole cap.

The pure functions are tested without GitHub, Claude or a key; `github`, `gh_out` and the subprocess
calls are the only calls out.
"""

from __future__ import annotations

import base64
import fnmatch
import hashlib
import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import time
import unicodedata
import urllib.request
from dataclasses import asdict, dataclass, field
from datetime import UTC, datetime
from pathlib import Path

REPO = "levtovhaim/rarebit"
API = "https://api.github.com"
TASK_LABEL = "agent-task"
# Who may write an issue an agent follows. Only they (and maintainers) can edit it later, so a trusted
# author plus the label (triage access) is the gate; anyone can open an issue on a public repository.
TRUSTED_AUTHORS = ("OWNER", "MEMBER", "COLLABORATOR")
DEFAULT_MONTHLY_USD = 10.0  # ADR 0004's LLM budget; RAREBIT_AGENTS_MONTHLY_USD overrides it
SWITCH_POLL_S = 30  # how often a running run reads LLM_ENABLED again
WATCH_TICK_S = 0.5  # how often the main thread wakes, so a signal's handler runs at once (watch)
SWITCH_READ_FAILURES = 3  # reads in a row that fail before the switch counts as off (fail closed)
GH_TIMEOUT_S = 20  # a gh call that hangs counts as failed, so it can't blind the switch
PUSH_TIMEOUT_S = 120
# Past --timeout-min, a session's own `timeout` ends it even if plat is gone (plat's own stop comes first).
SESSION_BACKSTOP_S = 120
# The oldest Claude Code these settings were checked on: it refused to start without the sandbox.
MIN_CLAUDE = (2, 1, 330)
# What the agent App may hold, and what its tokens ask for (ADR 0090). Metadata read comes with every App.
APP_PERMISSIONS = {"contents": "write", "metadata": "read", "pull_requests": "write"}
TOKEN_PERMISSIONS = {"contents": "write", "pull_requests": "write"}
PROMPT_FILE = "platform/agents/prompt.md"
# Paths an agent commit may not touch: what credentialed CI jobs run (workflows, composite actions, the
# check scripts, the tool pins and every other config file mise reads, mise.lock with each tool's download
# and checksum (ADR 0164), the Makefile, infra/ for the plan), the rules for contributors, plat itself,
# what GitOps deploys from (the add-ons' values, the shared chart, the services' owners and tiers in
# catalog/), the tests that guard it (deploy/test/), the local cluster's setup, and the preview environments'
# guardrails: otherwise one commit could change a value and the check on it together. A person makes those
# changes (ADR 0090).
PROTECTED_DIRS = (
    ".github/", "ci/", "infra/", ".claude/", ".mise/", ".config/", "mise/", "platform/", "catalog/",
    "deploy/argocd/", "deploy/envs/", "deploy/preview/", "deploy/platform/", "deploy/charts/", "deploy/test/",
    "deploy/kind/",
)
# Inside a protected folder, what an agent may still change: Grafana's dashboards only change what a person
# sees (an agent-task issue adds a panel).
UNPROTECTED_DIRS = ("deploy/platform/dashboards/",)
PROTECTED_FILES = (
    ".mise.toml", "mise.toml", "mise.lock", ".tool-versions", "Makefile", ".pre-commit-config.yaml",
    "GNUmakefile", "makefile",  # GNU make reads either before Makefile: it would replace what `make check` runs
    "renovate.json", "CLAUDE.md", ".gitattributes", ".gitignore", ".gitleaks.toml", ".gitleaksignore",
    ".trivyignore", "zizmor.yml",
)
# Files protected in any folder, not only at the top, whatever their case (a checkout on Windows or macOS
# reads .GitAttributes too): git applies a .gitattributes to the folder it's in, and one can hide a file's
# diff from review (`-diff`, `linguist-generated`) or keep its content out of the repository and the checks
# on it (`filter=lfs`).
PROTECTED_NAMES = (".gitattributes",)
# mise's other config and lock files at the top of the repository: a local or per-environment config (and
# the lock each can have of its own) pins tools around .mise.toml and mise.lock, and .miserc.toml chooses
# which environments' configs load.
PROTECTED_PATTERNS = ("mise.*.toml", ".mise.*.toml", "mise.*.lock", ".mise*.lock", ".miserc*.toml")
# Credentials and history in the home directory that no agent may read.
HOME_SECRET_DIRS = (".aws", ".ssh", ".kube", ".docker", ".gnupg", ".config/gh", ".config/rarebit", ".claude")
HOME_SECRET_FILES = (".git-credentials", ".netrc", ".gitconfig", ".npmrc", ".pypirc", ".bash_history", ".zsh_history")
# Control and bidirectional characters: they can hide or reorder text in a terminal or on GitHub.
CONTROL = re.compile("[\x00-\x08\x0b\x0c\x0e-\x1f\x7f​-‏‪-‮⁦-⁩﻿]")


class AgentError(RuntimeError):
    """A refusal with a reason a person can act on."""


# ---------------------------------------------------------------- the agent GitHub App's token


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def jwt_unsigned(app_id: str, now: int) -> str:
    """The App's JWT before signing: GitHub takes at most 10 minutes; iat 60 s back covers clock drift."""
    iss: int | str = int(app_id) if app_id.isdigit() else app_id  # an App ID or a client ID
    header = {"alg": "RS256", "typ": "JWT"}
    payload = {"iat": now - 60, "exp": now + 540, "iss": iss}

    def enc(d: dict) -> str:
        return b64url(json.dumps(d, separators=(",", ":")).encode())

    return f"{enc(header)}.{enc(payload)}"


def check_key_file(path: Path) -> None:
    """The private key must exist and be readable by its owner only (it mints tokens until it's revoked)."""
    if not path.is_file():
        raise AgentError(f"no agent App key at {path} (RAREBIT_AGENT_APP_KEY)")
    mode = path.stat().st_mode & 0o777
    if os.name == "posix" and mode & 0o077:
        raise AgentError(f"{path} is readable by others (mode {mode:o}): chmod 600 it, in your Linux home")


def app_jwt(app_id: str, key: Path, now: int | None = None) -> str:
    check_key_file(key)
    unsigned = jwt_unsigned(app_id, int(time.time()) if now is None else now)
    sig = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(key), "-binary"],
        input=unsigned.encode(),
        capture_output=True,
        check=True,
    ).stdout
    return f"{unsigned}.{b64url(sig)}"


def github(method: str, path: str, token: str, body: dict | None = None) -> dict:
    """One GitHub REST call with a bearer token (the App's JWT or an installation token)."""
    req = urllib.request.Request(
        API + path,
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "rarebit-plat",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as resp:  # noqa: S310 (a fixed https host)
        raw = resp.read()
    return json.loads(raw) if raw else {}


def permission_problems(perms: dict[str, str], allowed: dict[str, str]) -> list[str]:
    """What differs from the allowed set: every extra permission and every different level."""
    problems = [f"{k}: {v} (must be no access)" for k, v in sorted(perms.items()) if k not in allowed]
    problems += [f"{k}: {perms.get(k, 'none')} (must be {v})" for k, v in sorted(allowed.items()) if perms.get(k) != v]
    return problems


@dataclass(frozen=True)
class Token:
    token: str = field(repr=False)
    expires_at: str
    app_slug: str


def installation_token(repo: str, jwt: str, call=github) -> Token:
    """A token for this one repository with contents + pull requests (write), after checking that the App
    holds nothing more and is installed on this repository alone."""
    inst = call("GET", f"/repos/{repo}/installation", jwt)
    problems = permission_problems(inst.get("permissions", {}), APP_PERMISSIONS)
    if problems:
        raise AgentError("the agent App may hold only contents and pull requests (write): " + "; ".join(problems))
    if inst.get("repository_selection") != "selected":
        raise AgentError("install the agent App on selected repositories only (this one)")
    tok = call(
        "POST",
        f"/app/installations/{inst['id']}/access_tokens",
        jwt,
        {"repositories": [repo.split("/", 1)[1]], "permissions": TOKEN_PERMISSIONS},
    )
    token = Token(token=tok.get("token", ""), expires_at=tok.get("expires_at", ""), app_slug=inst.get("app_slug", ""))
    granted = {k: v for k, v in tok.get("permissions", {}).items() if k != "metadata"}
    names = [r.get("full_name") for r in tok.get("repositories") or []]
    if granted != TOKEN_PERMISSIONS or tok.get("repository_selection") != "selected" or names not in ([], [repo]):
        revoke(token, call)
        raise AgentError(f"GitHub granted a different token than asked: {granted}, {names}")
    listing = call("GET", "/installation/repositories", token.token)
    installed = [r.get("full_name") for r in listing.get("repositories") or []]
    if installed != [repo]:
        revoke(token, call)
        raise AgentError(f"the agent App is installed on {installed}: it must be on {repo} alone")
    return token


def revoke(token: Token, call=github) -> None:
    """Ends an installation token before its hour is up (best effort: it expires anyway)."""
    try:
        call("DELETE", "/installation/token", token.token)
    except Exception:  # noqa: BLE001 (a failed revoke must not hide the error that led here)
        pass


def app_config(env: dict[str, str]) -> tuple[str, Path]:
    app_id = env.get("RAREBIT_AGENT_APP_ID", "")
    key = env.get("RAREBIT_AGENT_APP_KEY", "")
    if not app_id or not key:
        raise AgentError("set RAREBIT_AGENT_APP_ID and RAREBIT_AGENT_APP_KEY (.mise.local.toml; docs/runbooks/agents.md)")
    return app_id, Path(key).expanduser()


def bot_identity(slug: str, user_id: int) -> tuple[str, str]:
    """The name and email GitHub shows as the App's bot on commits."""
    return f"{slug}[bot]", f"{user_id}+{slug}[bot]@users.noreply.github.com"


# ---------------------------------------------------------------- money: kill switch, caps, ledger


def llm_enabled(value: str | None) -> bool:
    return (value or "").strip().lower() == "true"


@dataclass
class Switch:
    """LLM_ENABLED, read again while a run goes on. Any value other than true stops the run at once. A read
    that fails (no network, gh logged out, the variable deleted) counts too, after SWITCH_READ_FAILURES in a
    row, so one network blip doesn't end a run but an unreadable switch never keeps it going."""

    failures: int = 0

    def says_stop(self, value: str | None) -> bool:
        if value is None:
            self.failures += 1
            return self.failures >= SWITCH_READ_FAILURES
        self.failures = 0
        return not llm_enabled(value)


def ledger_cost(result: str, reported: float, budget: float) -> float:
    """What the ledger charges one session: the cost Claude Code reported, or, when the session ended without
    a result (stopped, timed out, crashed), its whole cap, since what it spent is then unknown."""
    reported = max(0.0, reported)
    if result in ("", "missing"):
        return round(max(reported, budget), 4)
    return round(reported, 4)


def ledger_file(env: dict[str, str]) -> Path:
    state = Path(env.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "rarebit" / "agents-ledger.jsonl"


def month_spend(lines: list[str], month: str) -> float:
    """Dollars (list price, as Claude Code reports them) spent by agents in a month (YYYY-MM). A session's
    reservation (its cap, written before it starts) counts until its final line replaces it, so a session
    whose plat died before writing that line is charged its cap."""
    total, finals, reserved = 0.0, set(), {}
    for line in lines:
        if not line.strip():
            continue
        entry = json.loads(line)
        if not str(entry.get("at", "")).startswith(month):
            continue
        key = (entry.get("run"), entry.get("issue"))
        if "reserved_usd" in entry:
            reserved[key] = max(0.0, float(entry.get("reserved_usd") or 0))
        else:
            total += max(0.0, float(entry.get("cost_usd") or 0))
            finals.add(key)
    total += sum(usd for key, usd in reserved.items() if key not in finals)
    return round(total, 4)


def ledger_append(path: Path, entry: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a", encoding="utf-8") as f:
        f.write(json.dumps(entry) + "\n")


def check_budget(count: int, per_agent: float, spent: float, cap: float) -> float:
    """Refuses a run whose worst case passes the monthly cap; returns that worst case."""
    worst = round(count * per_agent, 2)
    if spent + worst > cap:
        raise AgentError(
            f"{count} agents x ${per_agent:.2f} = up to ${worst:.2f}, and ${spent:.2f} is spent this month: "
            f"that passes the monthly cap of ${cap:.2f} (RAREBIT_AGENTS_MONTHLY_USD)"
        )
    return worst


def claude_version(out: str) -> tuple[int, int, int]:
    m = re.match(r"\s*(\d+)\.(\d+)\.(\d+)", out)
    if not m:
        raise AgentError(f"can't read Claude Code's version from {out.strip()[:60]!r}")
    return int(m.group(1)), int(m.group(2)), int(m.group(3))


def check_claude_version(out: str) -> None:
    """Older versions may ignore a sandbox setting without a word: refuse them (`claude update`)."""
    have = claude_version(out)
    if have < MIN_CLAUDE:
        raise AgentError(f"Claude Code {'.'.join(map(str, have))} is older than {'.'.join(map(str, MIN_CLAUDE))}: run `claude update`")


# ---------------------------------------------------------------- issues and the prompt


@dataclass(frozen=True)
class Issue:
    number: int
    title: str
    body: str
    author_association: str = "OWNER"


def clean_text(text: str) -> str:
    return CONTROL.sub("", text)


def branch_for(number: int) -> str:
    return f"agent/issue-{number}"


def pick_issues(issues: list[Issue], taken: set[int], count: int, wanted: list[int] | None = None) -> list[Issue]:
    """The oldest open tasks by a trusted author without an agent branch yet, or exactly the ones asked for."""
    free = [i for i in sorted(issues, key=lambda i: i.number) if i.number not in taken]
    untrusted = {i.number for i in free if i.author_association not in TRUSTED_AUTHORS}
    if wanted:
        bad = [n for n in wanted if n in untrusted]
        if bad:
            raise AgentError(f"opened by someone without write access to the repository: {bad}")
        by_number = {i.number: i for i in free}
        missing = [n for n in wanted if n not in by_number]
        if missing:
            raise AgentError(f"not open with label {TASK_LABEL}, or already has a branch: {missing}")
        return [by_number[n] for n in wanted]
    usable = [i for i in free if i.number not in untrusted]
    if len(usable) < count:
        raise AgentError(f"{count} agents asked, {len(usable)} open {TASK_LABEL} issues by trusted authors without a branch")
    return usable[:count]


def taken_numbers(ls_remote: str) -> set[int]:
    """Issue numbers that already have an agent/issue-N branch, from `git ls-remote --heads` output."""
    return {int(m) for m in re.findall(r"refs/heads/agent/issue-(\d+)$", ls_remote, flags=re.M)}


def new_fence() -> str:
    return f"ISSUE-{secrets.token_hex(8)}"


def render_prompt(template: str, issue: Issue, fence: str) -> str:
    """The prompt, with the issue's title and body between a marker made fresh for each run, so the text
    can't close the fence it sits in."""

    def scrub(text: str) -> str:
        return clean_text(text).replace(fence, "")

    return (
        template.replace("{number}", str(issue.number))
        .replace("{branch}", branch_for(issue.number))
        .replace("{fence}", fence)
        .replace("{title}", scrub(issue.title))
        .replace("{body}", scrub(issue.body).strip() or "(no description)")
    )


# ---------------------------------------------------------------- where agents work, and what they may touch


@dataclass(frozen=True)
class Layout:
    home: Path
    run_id: str

    @property
    def mirror(self) -> Path:
        return self.home / "mirror.git"

    @property
    def tools(self) -> Path:
        return self.home / "tools"

    @property
    def run_dir(self) -> Path:
        return self.home / "runs" / self.run_id

    def clone(self, number: int) -> Path:
        return self.home / "work" / self.run_id / f"issue-{number}"

    def cache(self, number: int) -> Path:
        return self.home / "cache" / self.run_id / f"issue-{number}"


def agents_home(env: dict[str, str]) -> Path:
    return Path(env.get("RAREBIT_AGENTS_HOME") or Path.home() / ".local" / "share" / "rarebit-agents")


def _siblings(root: Path, keep: list[str]) -> list[str]:
    """Every entry under root except the chain root/keep[0]/keep[1]/...: the paths to hide around it."""
    hidden, here = [], root
    for name in keep:
        if here.is_dir():
            hidden += [str(p) for p in sorted(here.iterdir()) if p.name != name]
        here = here / name
    return hidden


def hidden_paths(layout: Layout, number: int, home: Path) -> list[str]:
    """What no agent command may read: every Windows drive and anything else under /mnt (the operator's
    checkout included), the credentials and history in the home directory, and everything in the agents'
    home but this agent's own clone and cache: the mirror, the runs' logs, the other agents."""
    hidden = ["/mnt"]
    hidden += [str(home / p) for p in HOME_SECRET_DIRS + HOME_SECRET_FILES]
    if layout.home.is_dir():
        hidden += [str(p) for p in sorted(layout.home.iterdir()) if p.name not in ("work", "cache")]
    for top in ("work", "cache"):
        hidden += _siblings(layout.home / top, [layout.run_id, f"issue-{number}"])
    return hidden


def _overlaps(a: Path, b: Path) -> bool:
    return a == b or a.is_relative_to(b) or b.is_relative_to(a)


def tool_read_roots(dirs: list[str], home: Path, hidden: list[str] | tuple[str, ...] = ()) -> list[str]:
    """The folders a session must be able to read for the tools on its PATH (ADRs 0115, 0116). Claude Code's
    sandbox hides the whole home directory (an empty /home, with the clone and a few of its own paths bound
    back), so the tools mise installs there can't run. Only a tool's folder of an install tree is re-opened,
    read-only: for a bin directory under <home>/.../installs/<tool>/<version>/, <home>/.../installs/<tool>. The
    version aliases next to the versions (python/3.14) come with it: yamllint's interpreter is one. Paths are
    normalized first (no `..` trick); anything else under home, anything outside it (visible anyway), and any
    folder that is, holds or sits in a hidden path is left out."""
    roots: set[str] = set()
    for d in dirs:
        path = Path(os.path.normpath(d))
        if not path.is_absolute() or path == home or not path.is_relative_to(home):
            continue
        parts = path.parts
        if "installs" not in parts:
            continue
        i = len(parts) - 1 - parts[::-1].index("installs")
        if len(parts) < i + 3:
            continue
        root = Path(*parts[: i + 2])
        if root.resolve() != root:  # a link would re-open what it points at
            continue
        if any(_overlaps(root, Path(h)) for h in hidden):
            continue
        roots.add(str(root))
    return sorted(roots)


def agent_settings(layout: Layout, number: int, home: Path, tool_dirs: list[str] | tuple[str, ...] = ()) -> dict:
    """The settings every agent runs with (passed with --settings; ADR 0091). Two layers:
    Claude Code's permission rules decide which tools and commands run at all (anything not allowed is
    denied: dontAsk, no prompts), and the OS sandbox (bubblewrap) confines what those commands can read,
    write and reach, because `make check` runs code from the clone that the agent may have edited.
    `tool_dirs` are the bin directories on the session's PATH: the sandbox lets it read their installs."""
    wt, cache = layout.clone(number), layout.cache(number)
    hidden = hidden_paths(layout, number, home)
    permissions: dict = {
        "defaultMode": "dontAsk",  # headless: anything not allowed below is denied, with no prompt
        "disableBypassPermissionsMode": "disable",  # nothing can switch the checks off mid-run
        "blockReadsOutsideWorkingDirectories": True,  # the file tools stay in the clone (newer versions)
        "blockWritesOutsideWorkingDirectories": True,
        "allow": [
            f"Read(/{wt}/**)",  # read, search (Read rules cover Glob and Grep) ...
            f"Edit(/{wt}/**)",  # ... and change files, in this agent's own clone only (Edit rules cover Write)
            "Bash(make check)",  # the lint every commit needs (CLAUDE.md)
            "Bash(make cli)", "Bash(make game)", "Bash(make web)", "Bash(make bots)",  # each area's unit tests,
            "Bash(make validator)", "Bash(make native)", "Bash(make deploy)",  # none of them needs Docker
            "Bash(git status *)", "Bash(git diff *)", "Bash(git log *)", "Bash(git show *)",  # see its own work
            "Bash(git add *)", "Bash(git commit *)",  # record it locally: plat publishes, never the agent
        ],
        "deny": [
            "Bash(git push *)", "Bash(git remote *)", "Bash(git config *)", "Bash(git worktree *)",  # git stays local
            "Bash(gh *)",  # no GitHub (it holds no credential anyway)
            "Bash(aws *)", "Bash(kubectl *)", "Bash(terraform *)", "Bash(terragrunt *)", "Bash(helm *)",  # no infra (rule 2)
            "Bash(docker *)",  # the Docker socket is root on this machine
            "Bash(curl *)", "Bash(wget *)", "WebFetch", "WebSearch",  # no code or instructions pulled from the web
            "Bash(claude *)",  # a nested session could start with --bare, without the hooks
            "Read(//mnt/**)", "Edit(//mnt/**)",  # the Windows drives and the operator's checkout
            f"Read(/{layout.mirror}/**)", f"Read(/{layout.home}/runs/**)",
        ],
    }
    permissions["deny"] += [f"Read(~/{p}/**)" for p in HOME_SECRET_DIRS] + [f"Read(~/{p})" for p in HOME_SECRET_FILES]
    return {
        "permissions": permissions,
        "enableAllProjectMcpServers": False,
        "sandbox": {
            "enabled": True,
            "failIfUnavailable": True,  # no bubblewrap, no agent: never run unconfined
            "allowUnsandboxedCommands": False,  # the model can't ask to leave the sandbox
            "autoAllowBashIfSandboxed": False,  # the allowlist above still decides
            "network": {
                "strictAllowlist": True,
                "allowedDomains": [
                    "registry.npmjs.org",  # make game/web/bots: npm ci
                    "proxy.golang.org",  # make validator: go modules
                    "sum.golang.org",
                    "pypi.org",  # make cli: uv sync
                    "files.pythonhosted.org",
                    "github.com",  # native's GoogleTest (no GitHub credential
                    "codeload.github.com",  # exists inside the sandbox)
                    "objects.githubusercontent.com",
                ],
            },
            "filesystem": {
                "denyRead": hidden,
                # The pinned tools' installs, read-only: the sandbox hides the home directory they live in. tflint's
                # AWS ruleset is one of them (ADR 0180), so nothing else in the home directory is re-opened.
                "allowRead": tool_read_roots(list(tool_dirs), home, hidden),
                # The clone is writable by default; besides it, only this agent's own caches.
                "allowWrite": [str(cache)],
            },
        },
    }


def agent_command(prompt: str, settings: Path, model: str, budget: float, max_turns: int) -> list[str]:
    """Headless Claude Code. `--setting-sources user` keeps the user-level hooks and drops the clone's own
    project settings, whose hooks are files the agent can edit and would run outside the sandbox.
    Never --bare: it drops every hook."""
    return [
        "claude",
        "-p",
        prompt,
        "--model",
        model,
        "--settings",
        str(settings),
        "--setting-sources",
        "user",
        "--permission-mode",
        "dontAsk",
        "--strict-mcp-config",  # no MCP servers: only the built-in tools
        "--max-budget-usd",
        f"{budget:.2f}",
        "--max-turns",
        str(max_turns),
        "--output-format",
        "stream-json",
        "--verbose",
    ]


def backstop(cmd: list[str], timeout_s: int) -> list[str]:
    """The session under coreutils' `timeout`, set past plat's own timeout: plat stops it first, and if plat is
    gone (killed, crashed) the session still ends. SIGTERM, then SIGKILL 30 s later."""
    return ["timeout", "--signal=TERM", "--kill-after=30s", f"{timeout_s + SESSION_BACKSTOP_S}s", *cmd]


def agent_env(base: dict[str, str], tool_dirs: list[str], cache: Path, name: str, email: str) -> dict[str, str]:
    """A clean environment: no GitHub token, no AWS or cluster settings, no user git or npm config, the
    tools pinned in .mise.toml (without mise's [env], as in CI), this agent's own caches, and the App's
    bot as the commits' author."""
    keep = {k: base[k] for k in ("HOME", "USER", "LANG", "LC_ALL", "TZ") if k in base}
    return {
        **keep,
        "PATH": os.pathsep.join([*tool_dirs, base.get("PATH", "/usr/bin:/bin")]),
        "TERM": "dumb",
        "GIT_TERMINAL_PROMPT": "0",
        # The sandbox's proxy needs its credentials on the first CONNECT: after a 407 it drops the connection.
        # Claude Code tells git so through GIT_CONFIG_PARAMETERS, which pre-commit strips before it runs git;
        # this variable is one pre-commit keeps. (`make check` clones no hook repository since ADR 0172, so
        # it no longer depends on this; it stays for any git fetch through the proxy.)
        "GIT_HTTP_PROXY_AUTHMETHOD": "basic",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": name,
        "GIT_AUTHOR_EMAIL": email,
        "GIT_COMMITTER_NAME": name,
        "GIT_COMMITTER_EMAIL": email,
        "XDG_CACHE_HOME": str(cache),
        "PRE_COMMIT_HOME": str(cache / "pre-commit"),
        "GOCACHE": str(cache / "go-build"),
        "GOMODCACHE": str(cache / "go-mod"),
        "GOPATH": str(cache / "go"),
        "npm_config_cache": str(cache / "npm"),
        "npm_config_userconfig": "/dev/null",
        "UV_CACHE_DIR": str(cache / "uv"),
    }


# ---------------------------------------------------------------- git, as plat runs it (never as the agent)


def git_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    """plat's own git: no user or system config, so nothing configured elsewhere applies to its pushes."""
    return {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
            **(extra or {})}


def git(args: list[str], cwd: Path, env: dict[str, str] | None = None) -> str:
    return subprocess.run(["git", *args], cwd=cwd, env=env or git_env(), capture_output=True, text=True, check=True).stdout


def credential_args() -> list[str]:
    """Git reads the token from AGENT_GIT_TOKEN in its own environment, never from argv, a URL or a file,
    and the helper answers for github.com only."""
    helper = (
        '!f() { test "$1" = get || exit 0; h=; while IFS== read -r k v; do [ "$k" = host ] && h=$v; done; '
        '[ "$h" = github.com ] || exit 0; echo username=x-access-token; echo "password=$AGENT_GIT_TOKEN"; }; f'
    )
    return ["-c", "credential.helper=", "-c", f"credential.helper={helper}"]


def push(mirror: Path, repo: str, refspecs: list[str], token: Token) -> None:
    subprocess.run(
        ["git", *credential_args(), "push", "--quiet", f"https://github.com/{repo}.git", *refspecs],
        cwd=mirror, env=git_env({"AGENT_GIT_TOKEN": token.token}), check=True, capture_output=True, text=True,
        timeout=PUSH_TIMEOUT_S,
    )


def ensure_mirror(layout: Layout, repo: str) -> None:
    """A bare clone of main that plat owns, up to date."""
    if (layout.mirror / "HEAD").is_file():
        git(["fetch", "--quiet", "--no-tags", "origin", "+main:main"], layout.mirror)
    else:
        layout.home.mkdir(parents=True, exist_ok=True)
        git(["clone", "--quiet", "--bare", "--single-branch", "--branch", "main", f"https://github.com/{repo}.git",
             str(layout.mirror)], layout.home)


def tool_dirs(layout: Layout) -> list[str]:
    """The bin directories of the tools main's .mise.toml pins, from a copy plat owns (an agent's own copy
    is never trusted: mise would run its [env] and hooks outside the sandbox)."""
    layout.tools.mkdir(parents=True, exist_ok=True)
    (layout.tools / ".mise.toml").write_text(git(["show", "main:.mise.toml"], layout.mirror), encoding="utf-8")
    subprocess.run(["mise", "trust", "--quiet", str(layout.tools / ".mise.toml")], check=True, capture_output=True)
    out = subprocess.run(["mise", "-C", str(layout.tools), "bin-paths"], check=True, capture_output=True, text=True).stdout
    return [line.strip() for line in out.splitlines() if line.strip()]


def make_clone(layout: Layout, number: int, home: Path) -> Path:
    """The agent's clone on its branch, and its empty cache. pre-commit fills its own cache inside the sandbox
    (ADR 0115): a copy of the operator's names the operator's paths, which the sandbox hides, in its database
    and in its hook environments."""
    wt, cache = layout.clone(number), layout.cache(number)
    wt.parent.mkdir(parents=True, exist_ok=True)
    git(["clone", "--quiet", "--no-hardlinks", "--single-branch", "--branch", "main", str(layout.mirror), str(wt)],
        layout.home)
    git(["switch", "--quiet", "-c", branch_for(number)], wt)
    cache.mkdir(parents=True, exist_ok=True)
    record_clone(layout, number)
    return wt


def config_record(layout: Layout, number: int) -> Path:
    """Where plat keeps the digest of a clone's .git/config, in the run's folder, which no session can read."""
    return layout.run_dir / f"git-config-{number}.sha256"


def record_clone(layout: Layout, number: int) -> None:
    """The digest of the clone's .git/config as plat made it. git reads that config when plat fetches from the
    clone, outside the sandbox, so a changed one is refused (git_dir_problems)."""
    layout.run_dir.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256((layout.clone(number) / ".git" / "config").read_bytes()).hexdigest()
    config_record(layout, number).write_text(digest + "\n", encoding="utf-8")


def staging_ref(layout: Layout, number: int) -> str:
    return f"refs/agents/{layout.run_id}/issue-{number}"


def borrows_objects(alternates: Path) -> bool:
    """Whether a clone's objects/info/alternates points git at another object store. Claude Code's sandbox
    leaves an empty one in every clone, as a guard against a session writing a real one; an empty regular
    file borrows nothing. A symlink, anything but a regular file, or a single byte of content counts."""
    if not alternates.exists() and not alternates.is_symlink():
        return False
    if alternates.is_symlink() or not alternates.is_file():
        return True
    return alternates.stat().st_size > 0


def git_dir_problems(layout: Layout, number: int) -> list[str]:
    """Why plat must not fetch from a clone: anything that makes git, run by plat outside the sandbox, read
    refs, objects or config from somewhere other than the clone's own .git as plat made it."""
    gitdir = layout.clone(number) / ".git"
    if gitdir.is_symlink() or not gitdir.is_dir():
        return ["it isn't the clone's own .git directory any more"]
    problems = []
    for name in ("commondir", "gitdir"):  # either one points git at another repository's refs, objects, config
        if (gitdir / name).exists() or (gitdir / name).is_symlink():
            problems.append(f"it has {name}, which points git at another repository")
    for sub in ("objects", "objects/info"):
        if (gitdir / sub).is_symlink() or not (gitdir / sub).is_dir():
            problems.append(f"its {sub} is a symlink or not a directory")
    if borrows_objects(gitdir / "objects" / "info" / "alternates"):
        problems.append("it borrows objects from elsewhere (objects/info/alternates)")
    config, record = gitdir / "config", config_record(layout, number)
    if not record.is_file():
        problems.append("plat has no record of its .git/config")
    elif config.is_symlink() or not config.is_file() or \
            hashlib.sha256(config.read_bytes()).hexdigest() != record.read_text(encoding="utf-8").strip():
        problems.append("its .git/config changed since plat made the clone")
    return problems


def fetch_agent_branch(layout: Layout, number: int) -> str:
    """The agent's branch, fetched into the mirror. plat never pushes from the agent's own repository."""
    gitdir = layout.clone(number) / ".git"
    problems = git_dir_problems(layout, number)
    if problems:
        raise AgentError(f"{gitdir}: {'; '.join(problems)}")
    ref = staging_ref(layout, number)
    try:
        git(["fetch", "--quiet", "--no-tags", str(layout.clone(number)), f"+refs/heads/{branch_for(number)}:{ref}"],
            layout.mirror)
    except subprocess.CalledProcessError as exc:
        raise AgentError(f"no branch {branch_for(number)} to fetch: {exc.stderr.strip()[-200:]}") from exc
    return git(["rev-parse", ref], layout.mirror).strip()


def protected(path: str) -> bool:
    return (path in PROTECTED_FILES or path.rsplit("/", 1)[-1].casefold() in PROTECTED_NAMES
            or any(fnmatch.fnmatchcase(path, p) for p in PROTECTED_PATTERNS)
            or (path.startswith(PROTECTED_DIRS) and not path.startswith(UNPROTECTED_DIRS)))


def commit_problems(on_main: bool, merges: list[str], commits: list[tuple[str, str, str, str, int]],
                    changes: list[tuple[str, str]], name: str, email: str, started: int) -> list[str]:
    """Why a fetched branch must not be published. commits: (author name, author email, committer name,
    committer email, commit time); changes: (new mode, path)."""
    problems = []
    if not on_main:
        problems.append("not based on main")
    if merges:
        problems.append(f"{len(merges)} merge commit(s)")
    if not commits:
        problems.append("no commit")
    for an, ae, cn, ce, ct in commits:
        if (an, ae, cn, ce) != (name, email, name, email):
            problems.append(f"a commit not made by the agent ({an} <{ae}>)")
            break
        if ct < started - 300:
            problems.append("a commit from before the run")
            break
    blocked = sorted({p for _, p in changes if protected(p)})
    if blocked:
        problems.append(f"protected paths, which a person changes: {', '.join(blocked[:8])}")
    odd = sorted({p for mode, p in changes if mode in ("120000", "160000")})
    if odd:
        problems.append(f"a symlink or submodule: {', '.join(odd[:8])}")
    # a name that doesn't read as what it is: a right-to-left override reverses it on GitHub and in a terminal.
    # Control, format (bidirectional marks, zero-width characters) and line or paragraph separator characters;
    # Hebrew letters and points are none of these.
    hidden = sorted({p for _, p in changes if any(unicodedata.category(c) in ("Cc", "Cf", "Zl", "Zp") for c in p)})
    if hidden:
        problems.append(f"a path with control or bidirectional characters: {', '.join(ascii(p) for p in hidden[:8])}")
    return problems


def inspect_commits(layout: Layout, sha: str) -> tuple[bool, list[str], list[tuple[str, str, str, str, int]], list[tuple[str, str]]]:
    m = layout.mirror
    on_main = subprocess.run(["git", "merge-base", "--is-ancestor", "main", sha], cwd=m, env=git_env()).returncode == 0
    merges = git(["rev-list", "--merges", f"main..{sha}"], m).split()
    commits = []
    for line in git(["log", "--format=%an%x00%ae%x00%cn%x00%ce%x00%ct", f"main..{sha}"], m).splitlines():
        an, ae, cn, ce, ct = line.split("\x00")
        commits.append((an, ae, cn, ce, int(ct)))
    # -z: each path as it is, not quoted. git quotes a name with a non-ASCII byte, a quote, a backslash or a
    # control character, and a quoted "infra/…" doesn't start with infra/, so protected() would let it through.
    fields = git(["diff", "--raw", "-z", "--no-renames", f"main...{sha}"], m).split("\x00")
    if fields[-1] == "":
        fields.pop()
    if len(fields) % 2 or not all(f.startswith(":") for f in fields[::2]):
        raise AgentError(f"can't read the changes of {sha[:12]}: git's listing isn't what plat expects")
    changes = [(meta.split()[1], path) for meta, path in zip(fields[::2], fields[1::2], strict=True)]
    return on_main, merges, commits, changes


def secret_scan(layout: Layout, sha: str, dirs: list[str]) -> None:
    """gitleaks, the version .mise.toml pins, over the agent's commits, with main's rules (never the agent's)."""
    gitleaks = next((str(Path(d) / "gitleaks") for d in dirs if (Path(d) / "gitleaks").is_file()), None)
    if gitleaks is None:
        raise AgentError("gitleaks isn't among .mise.toml's tools: refusing to publish unscanned")
    args = [gitleaks, "git", str(layout.mirror), f"--log-opts=main..{sha}", "--no-banner", "--redact", "--exit-code", "1"]
    try:
        cfg = git(["show", "main:.gitleaks.toml"], layout.mirror)
        (layout.tools / ".gitleaks.toml").write_text(cfg, encoding="utf-8")
        args += ["--config", str(layout.tools / ".gitleaks.toml")]
    except subprocess.CalledProcessError:
        pass  # main has no config of its own: gitleaks's default rules
    found = subprocess.run(args, capture_output=True, text=True, env=git_env())
    if found.returncode != 0:
        raise AgentError(f"gitleaks found something in the agent's commits: {found.stdout.strip()[-300:]}")


# ---------------------------------------------------------------- one agent's record and its pull request


@dataclass
class AgentRecord:
    issue: int
    title: str
    branch: str
    clone: str
    model: str
    started_at: str = ""
    finished_at: str = ""
    exit_code: int | None = None
    timed_out: bool = False
    result: str = ""  # Claude Code's result subtype: success, error_max_turns, error_max_budget_usd, ...
    cost_usd: float = 0.0  # as Claude Code reported it, at list price
    charged_usd: float = 0.0  # what the ledger counts: cost_usd, or the whole cap without a result
    turns: int = 0
    input_tokens: int = 0
    output_tokens: int = 0
    cache_read_tokens: int = 0
    commits: int = 0
    sha: str = ""
    pushed_at: str = ""
    pr: int | None = None
    pr_url: str = ""
    error: str = ""


def parse_result(stream: str) -> dict:
    """The last `result` event of a stream-json log ({} when the session died before one)."""
    last: dict = {}
    for line in stream.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if event.get("type") == "result":
            last = event
    return last


def apply_result(rec: AgentRecord, result: dict) -> None:
    """The result's figures into the record. A result whose figures can't be read counts as missing, so
    the ledger charges the session's whole cap (ledger_cost)."""
    try:
        usage = result.get("usage") or {}
        rec.result = str(result.get("subtype") or ("missing" if not result else ""))
        rec.cost_usd = max(0.0, float(result.get("total_cost_usd") or 0))
        rec.turns = int(result.get("num_turns") or 0)
        rec.input_tokens = int(usage.get("input_tokens") or 0)
        rec.output_tokens = int(usage.get("output_tokens") or 0)
        rec.cache_read_tokens = int(usage.get("cache_read_input_tokens") or 0)
    except (AttributeError, TypeError, ValueError):
        rec.result, rec.cost_usd = "missing", 0.0


def _ts(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def now_iso() -> str:
    return datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


CLOSING = re.compile(r"\b(close[sd]?|fix(?:e[sd])?|resolve[sd]?)(\s+)#(\d+)", re.I)


def sanitize(text: str, issue: int) -> str:
    """The agent's words, made safe to show: no hidden HTML comments, control or bidi characters, no
    @-mentions that notify, and no closing keyword for an issue other than its own."""
    text = re.sub(r"<!--.*?(-->|$)", "", text, flags=re.S)
    text = clean_text(text)
    text = re.sub(r"(?<![\w`])@([A-Za-z0-9][A-Za-z0-9-]*)", r"`@\1`", text)
    return CLOSING.sub(lambda m: m.group(0) if m.group(3) == str(issue) else f"refs #{m.group(3)}", text)


def pr_text(subject: str, body: str, rec: AgentRecord, run_id: str) -> tuple[str, str]:
    """The pull request's title and body: the agent's commit message, sanitized and marked as the agent's."""
    title = sanitize(subject.splitlines()[0] if subject.strip() else f"agent: issue #{rec.issue}", rec.issue).strip()
    text = sanitize(body, rec.issue).strip()
    if not re.search(rf"\b(closes|fixes|resolves)\s+#{rec.issue}\b", text, flags=re.I):
        text += f"\n\nCloses #{rec.issue}"
    minutes = (_ts(rec.finished_at) - _ts(rec.started_at)).total_seconds() / 60 if rec.started_at and rec.finished_at else 0
    return title[:240], (
        f"**Written by an agent** (`plat agents run`, run `{run_id}`); read it as the agent's account, not a review.\n\n"
        f"{text}\n\n---\n{rec.model}, {rec.turns} turns, {minutes:.0f} min, about ${rec.cost_usd:.2f} at list price."
    )


def leaks_local_paths(text: str, home: Path) -> bool:
    return str(home) in text or "/mnt/" in text


def publish(layout: Layout, rec: AgentRecord, repo: str, mint, identity: tuple[str, str], started: int,
            dirs: list[str], home: Path, stopped=lambda: False) -> None:
    """Fetch, check, push and open the pull request, as the agent App; the token is revoked at the end.
    A run that stops meanwhile publishes nothing more: `stopped` is asked again before the token and before
    the pull request."""

    def check_stop() -> None:
        if stopped():
            raise AgentError("the run was stopped")

    sha = fetch_agent_branch(layout, rec.issue)
    on_main, merges, commits, changes = inspect_commits(layout, sha)
    problems = commit_problems(on_main, merges, commits, changes, identity[0], identity[1], started)
    if problems:
        raise AgentError("; ".join(problems))
    secret_scan(layout, sha, dirs)
    rec.commits, rec.sha = len(commits), sha
    first = git(["rev-list", "--reverse", f"main..{sha}"], layout.mirror).split()[0]
    subject = git(["log", "-1", "--format=%s", first], layout.mirror)
    body = git(["log", "-1", "--format=%b", first], layout.mirror)
    title, text = pr_text(subject, body, rec, layout.run_id)
    if leaks_local_paths(title + text, home):
        raise AgentError("the commit message names a local path")
    check_stop()
    token: Token = mint()
    try:
        push(layout.mirror, repo, [f"{sha}:refs/heads/{rec.branch}"], token)
        rec.pushed_at = now_iso()
        check_stop()
        out = subprocess.run(
            ["gh", "pr", "create", "--repo", repo, "--base", "main", "--head", rec.branch, "--title", title, "--body", text],
            env={**os.environ, "GH_TOKEN": token.token, "GH_PROMPT_DISABLED": "1"},
            check=True, capture_output=True, text=True, timeout=GH_TIMEOUT_S,
        ).stdout.strip()
    finally:
        revoke(token)
    rec.pr_url = out.splitlines()[-1] if out else ""
    m = re.search(r"/pull/(\d+)", rec.pr_url)
    rec.pr = int(m.group(1)) if m else None


def run_agent(cmd: list[str], cwd: Path, env: dict[str, str], log: Path, timeout_s: int,
              procs: dict[int, subprocess.Popen], stop=None) -> tuple[int, bool]:
    """One headless session, its stream-json in `log`. Its whole process group is killed when it ends,
    so nothing it started outlives it. `stop` (an Event) set by then kills it at once: the run is stopping,
    and the stopper set it before killing what was in `procs`, so a session registered too late kills itself."""
    with log.open("w", encoding="utf-8") as out:
        proc = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
        procs[proc.pid] = proc
        if stop is not None and stop.is_set():
            _killpg(proc.pid, signal.SIGKILL)
        timed_out = False
        try:
            proc.wait(timeout=timeout_s)
        except subprocess.TimeoutExpired:
            timed_out = True
            _killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                pass
        finally:
            _killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            procs.pop(proc.pid, None)
        return proc.returncode, timed_out


def _killpg(pgid: int, sig: int) -> None:
    try:
        os.killpg(pgid, sig)
    except (ProcessLookupError, PermissionError):
        pass


class Stopper:
    """A run's one way to stop, whatever asks: the switch, a signal, an error. Idempotent, and safe from a
    signal handler: the first reason is kept, and every call kills every session's process group again.
    The event is set before the kill, and run_agent registers a session before it checks the event, so a
    session can't miss both."""

    def __init__(self) -> None:
        import threading

        self.event = threading.Event()
        self.procs: dict[int, subprocess.Popen] = {}
        self.reason = ""

    @property
    def stopped(self) -> bool:
        return self.event.is_set()

    def stop(self, reason: str) -> None:
        if not self.reason:
            self.reason = reason
        self.event.set()
        for pid in list(self.procs):
            _killpg(pid, signal.SIGKILL)


def watch(futures: list, read_switch, stopper: Stopper, poll_s: float = SWITCH_POLL_S,
          tick_s: float = WATCH_TICK_S) -> str:
    """Waits until every session of the run has ended, reading the kill switch every poll_s meanwhile; a
    switch that's off stops the run, which ends the sessions. Returns why the run stopped ("" if it didn't).
    An agent's unexpected error stops the run too, then is raised.

    It wakes every tick_s: Linux hands a signal to any thread, and Python runs the handler only when the
    main thread next runs, so a signal that lands on a worker would otherwise wait out the whole poll."""
    from concurrent.futures import FIRST_EXCEPTION, wait

    switch, pending = Switch(), set(futures)
    next_read = time.monotonic() + poll_s
    while pending:
        done, pending = wait(pending, timeout=tick_s, return_when=FIRST_EXCEPTION)
        for future in done:
            if future.exception() is not None:
                stopper.stop(f"an agent's error: {future.exception()}")
                raise future.exception()
        if pending and not stopper.stopped and time.monotonic() >= next_read:
            next_read = time.monotonic() + poll_s
            if switch.says_stop(read_switch()):
                stopper.stop("LLM_ENABLED is not true any more")
    return stopper.reason


# The sessions run in their own process groups (run_agent), so no signal to plat reaches them: plat kills
# them. uv forwards SIGTERM and SIGHUP to plat, so `pkill` or a closed terminal can deliver a signal twice,
# a millisecond apart: the handler stops the run itself and raises nothing, so a second signal is harmless.
STOP_SIGNALS = ("SIGINT", "SIGTERM", "SIGHUP", "SIGQUIT")


def _signals_stop(stopper: Stopper) -> list[tuple[int, object]]:
    """Each stop signal stops the run (Stopper.stop) until _restore_signals; off the main thread (tests)
    nothing changes."""
    import threading

    if threading.current_thread() is not threading.main_thread():
        return []

    def on_signal(signum, frame):
        stopper.stop(f"signal {signal.Signals(signum).name}")

    return [(sig, signal.signal(sig, on_signal)) for sig in (getattr(signal, n, None) for n in STOP_SIGNALS) if sig]


def _restore_signals(handlers: list[tuple[int, object]]) -> None:
    for sig, previous in handlers:
        signal.signal(sig, previous if previous is not None else signal.SIG_DFL)


def write_manifest(run_dir: Path, run: dict, records: list[AgentRecord]) -> None:
    run_dir.mkdir(parents=True, exist_ok=True)
    data = {**run, "agents": [asdict(r) for r in records]}
    tmp = run_dir / "run.json.tmp"
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    tmp.replace(run_dir / "run.json")


def load_manifest(run_dir: Path) -> dict:
    path = run_dir / "run.json"
    if not path.is_file():
        raise AgentError(f"no run at {run_dir}")
    return json.loads(path.read_text(encoding="utf-8"))


# ---------------------------------------------------------------- the run: N agents at once


@dataclass(frozen=True)
class RunOptions:
    count: int
    model: str
    budget_usd: float
    max_turns: int
    timeout_min: int
    issues: tuple[int, ...] = ()
    dry_run: bool = False
    repo: str = REPO


def gh_out(args: list[str]) -> str:
    """A `gh` call with the caller's own login (reads only: issues, variables), bounded in time."""
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True, timeout=GH_TIMEOUT_S).stdout


def gh_variable(name: str, repo: str) -> str | None:
    """The variable's value, or None when it can't be read (an error, no gh, or no answer in time)."""
    try:
        return gh_out(["variable", "get", name, "--repo", repo]).strip()
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError):
        return None


def open_tasks(repo: str) -> list[Issue]:
    raw = gh_out(["api", f"repos/{repo}/issues?labels={TASK_LABEL}&state=open&per_page=100"])
    return [
        Issue(int(i["number"]), i.get("title") or "", i.get("body") or "", i.get("author_association") or "NONE")
        for i in json.loads(raw)
        if "pull_request" not in i
    ]


def run_agents(opts: RunOptions, echo, confirm) -> tuple[Path | None, list[AgentRecord]]:
    """Checks, then N agents at once; each publishes its pull request as soon as it finishes. A dry run shows
    the issues and the worst case even while the kill switch is off; a real run is refused then."""
    from concurrent.futures import ThreadPoolExecutor
    from threading import Lock

    env = dict(os.environ)
    home = Path.home()
    switch = gh_variable("LLM_ENABLED", opts.repo)
    enabled = llm_enabled(switch)
    if not enabled and not opts.dry_run:
        if switch is None:  # an unreadable switch counts as off
            raise AgentError("can't read the repository variable LLM_ENABLED (gh logged out, older than 2.49, or no "
                             "network): it counts as off (the kill switch)")
        raise AgentError("the repository variable LLM_ENABLED is not true: LLM use is switched off (the kill switch)")
    check_claude_version(subprocess.run(["claude", "--version"], capture_output=True, text=True, check=True).stdout)
    remote = subprocess.run(["git", "ls-remote", "--heads", f"https://github.com/{opts.repo}.git", "agent/issue-*"],
                            capture_output=True, text=True, check=True, env=git_env()).stdout
    chosen = pick_issues(open_tasks(opts.repo), taken_numbers(remote), opts.count, list(opts.issues) or None)
    ledger = ledger_file(env)
    month = datetime.now(UTC).strftime("%Y-%m")
    spent = month_spend(ledger.read_text(encoding="utf-8").splitlines() if ledger.is_file() else [], month)
    cap = float(env.get("RAREBIT_AGENTS_MONTHLY_USD") or DEFAULT_MONTHLY_USD)
    worst = check_budget(len(chosen), opts.budget_usd, spent, cap)
    for i in chosen:
        echo(f"  #{i.number}  {clean_text(i.title)[:100]}")
    echo(f"{len(chosen)} agents ({opts.model}), each capped at ${opts.budget_usd:.2f} and {opts.max_turns} turns: "
         f"up to ${worst:.2f} at list price. Agents this month: ${spent:.2f} of ${cap:.2f}.")
    if opts.dry_run:
        if not enabled:
            echo("LLM_ENABLED is not true: a real run is refused until a person sets it (the kill switch).")
        return None, []
    echo(f"To stop the run at any time: Ctrl-C here, or `gh variable set LLM_ENABLED --body false --repo {opts.repo}` "
         f"(read every {SWITCH_POLL_S} s). Either kills every session.")
    confirm("Start them?")

    app_id, key = app_config(env)

    def mint() -> Token:
        return installation_token(opts.repo, app_jwt(app_id, key))

    first = mint()  # checks the App before any model call
    try:
        bot = github("GET", f"/users/{first.app_slug}%5Bbot%5D", first.token)
    finally:
        revoke(first)
    identity = bot_identity(first.app_slug, int(bot["id"]))

    layout = Layout(agents_home(env), datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ"))
    ensure_mirror(layout, opts.repo)
    dirs = tool_dirs(layout)
    template = git(["show", f"main:{PROMPT_FILE}"], layout.mirror)
    fence = new_fence()
    records = [AgentRecord(i.number, clean_text(i.title), branch_for(i.number), str(make_clone(layout, i.number, home)),
                           opts.model) for i in chosen]
    run = {"run_id": layout.run_id, "repo": opts.repo, "model": opts.model, "count": len(records),
           "budget_usd": opts.budget_usd, "max_turns": opts.max_turns, "started_at": now_iso(),
           "runner_fleet": gh_variable("RUNNER_FLEET", opts.repo) or "policy"}
    write_manifest(layout.run_dir, run, records)
    lock, stopper = Lock(), Stopper()
    started = int(time.time())

    def say(line: str) -> None:
        try:
            echo(line)
        except OSError:  # a closed terminal mustn't stop the bookkeeping
            pass

    def one(rec: AgentRecord, issue: Issue) -> None:
        """One agent, end to end. It never raises: what goes wrong is this agent's record, not the run's."""
        if stopper.stopped:
            rec.error = "not started: the run was stopped"
            return
        reserved = False
        try:
            settings = layout.run_dir / f"settings-{rec.issue}.json"
            settings.write_text(json.dumps(agent_settings(layout, rec.issue, home, dirs), indent=2), encoding="utf-8")
            cmd = backstop(agent_command(render_prompt(template, issue, fence), settings, opts.model, opts.budget_usd,
                                         opts.max_turns), opts.timeout_min * 60)
            log = layout.run_dir / f"issue-{rec.issue}.jsonl"
            env_a = agent_env(env, dirs, layout.cache(rec.issue), *identity)
            with lock:  # the cap is booked before the session starts; its final line replaces it (month_spend)
                ledger_append(ledger, {"at": now_iso(), "run": layout.run_id, "issue": rec.issue,
                                       "reserved_usd": opts.budget_usd})
            reserved = True
            rec.started_at = now_iso()
            rec.exit_code, rec.timed_out = run_agent(cmd, Path(rec.clone), env_a, log, opts.timeout_min * 60,
                                                     stopper.procs, stopper.event)
            rec.finished_at = now_iso()
            apply_result(rec, parse_result(log.read_text(encoding="utf-8", errors="replace")))
        except Exception as exc:  # noqa: BLE001 (this agent didn't run as planned; the others go on)
            rec.error = f"not run: {clean_text(str(exc)).strip()[-300:]}"
        finally:
            if reserved:  # no result read means the whole cap (ledger_cost)
                rec.charged_usd = ledger_cost(rec.result, rec.cost_usd, opts.budget_usd)
                with lock:
                    ledger_append(ledger, {"at": now_iso(), "run": layout.run_id, "issue": rec.issue,
                                           "cost_usd": rec.charged_usd, "reported_usd": rec.cost_usd})
        if not rec.error:
            if stopper.stopped:
                rec.error = "not published: the run was stopped"
            else:
                try:
                    publish(layout, rec, opts.repo, mint, identity, started, dirs, home, lambda: stopper.stopped)
                except Exception as exc:  # noqa: BLE001 (a failed publish is this agent's, not the run's)
                    detail = getattr(exc, "stderr", "") or str(exc)
                    rec.error = f"not published: {clean_text(str(detail)).strip()[-400:]}"
        with lock:
            write_manifest(layout.run_dir, run, records)
        say(f"  #{rec.issue}: {rec.result or 'no result'}, ${rec.cost_usd:.2f}, {rec.turns} turns, "
            f"{'PR ' + rec.pr_url if rec.pr_url else rec.error or 'no PR'}")

    by_number = {i.number: i for i in chosen}
    handlers = _signals_stop(stopper)  # before the first session, kept until the record is written
    try:
        pool = ThreadPoolExecutor(max_workers=len(records))
        futures = [pool.submit(one, r, by_number[r.issue]) for r in records]
        try:
            watch(futures, lambda: gh_variable("LLM_ENABLED", opts.repo), stopper, SWITCH_POLL_S)
        finally:
            if not all(f.done() for f in futures):  # leaving before the sessions ended: they end now
                stopper.stop("plat stopped waiting")
            pool.shutdown(wait=True)
            if stopper.stopped:
                run["stopped_at"], run["stopped_by"] = now_iso(), stopper.reason
            else:
                run["finished_at"] = now_iso()
            write_manifest(layout.run_dir, run, records)
    finally:
        _restore_signals(handlers)
    if stopper.stopped:
        raise AgentError(f"stopped ({stopper.reason}): every session still running was killed, published nothing "
                         f"more and was charged its whole cap; the record is in {layout.run_dir}")
    return layout.run_dir, records


def clean_run(home_dir: Path, run_id: str) -> list[str]:
    """Removes a run's clones and caches. Its pull requests, and the mirror's copy of its commits (which
    `plat bench agents` replays), stay."""
    layout = Layout(home_dir, run_id)
    data = load_manifest(layout.run_dir)
    removed = []
    for path in (home_dir / "work" / run_id, home_dir / "cache" / run_id):
        real = path.resolve()
        if not real.is_relative_to(home_dir.resolve()) or real == home_dir.resolve():
            raise AgentError(f"refusing to remove {path}: not inside {home_dir}")
        if real.exists():
            shutil.rmtree(real)
            removed.append(str(path))
    return [a["branch"] for a in data["agents"]] if removed else []
