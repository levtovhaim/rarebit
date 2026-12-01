"""plat agents: many headless Claude Code agents at once, one issue each (ADRs 0090-0092).

Each agent works in its own git worktree outside the main checkout, under Claude Code's permission
allowlist and OS sandbox (`agent_settings`), and holds no GitHub credential: it edits, tests and commits.
plat then checks the worktree, pushes the agent's branch and opens the pull request with a token of the
agent GitHub App that lives for one hour, scoped to this repository and to contents + pull requests.

Money (CLAUDE.md, LLM use): the repository variable LLM_ENABLED is the kill switch, every agent gets a
dollar cap (--max-budget-usd) and a turn cap, and a ledger refuses a run that would pass the monthly cap.

The pure functions are tested without GitHub, Claude or a key; `github` and the subprocess calls in
`app_jwt`, `run_agent` and `publish` are the only calls out.
"""

from __future__ import annotations

import base64
import json
import os
import re
import signal
import subprocess
import time
import urllib.request
from dataclasses import asdict, dataclass
from datetime import UTC, datetime
from pathlib import Path

REPO = "levtovhaim/rarebit"
API = "https://api.github.com"
TASK_LABEL = "agent-task"  # only people with triage access can label an issue, so the label is the trust gate
DEFAULT_MONTHLY_USD = 30.0  # RAREBIT_AGENTS_MONTHLY_USD overrides it
# What the agent App may hold, and what its tokens ask for (ADR 0090). Metadata read comes with every App.
APP_PERMISSIONS = {"contents": "write", "metadata": "read", "pull_requests": "write"}
TOKEN_PERMISSIONS = {"contents": "write", "pull_requests": "write"}
PROMPT_FILE = Path("platform/agents/prompt.md")
# The parts of the shared .git that git needs to commit in a worktree; the sandbox hides the rest.
GIT_NEEDS = ("HEAD", "config", "packed-refs", "objects", "refs", "logs", "worktrees", "FETCH_HEAD", "shallow")
# Credentials in the home directory that no agent command may read.
HOME_SECRETS = (".aws", ".ssh", ".kube", ".docker", ".config/gh", ".config/rarebit", ".claude", ".git-credentials", ".netrc")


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
    token: str
    expires_at: str
    app_slug: str


def installation_token(repo: str, jwt: str, call=github) -> Token:
    """A token for this one repository with contents + pull requests (write), after checking that the App
    itself holds nothing more and is installed on selected repositories only."""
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
    granted = {k: v for k, v in tok.get("permissions", {}).items() if k != "metadata"}
    if granted != TOKEN_PERMISSIONS or tok.get("repository_selection") != "selected":
        raise AgentError(f"GitHub granted a different token than asked: {granted}")
    return Token(token=tok["token"], expires_at=tok["expires_at"], app_slug=inst["app_slug"])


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


def ledger_file(env: dict[str, str]) -> Path:
    state = Path(env.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "rarebit" / "agents-ledger.jsonl"


def month_spend(lines: list[str], month: str) -> float:
    """Dollars (list price, as Claude Code reports them) spent by agents in a month (YYYY-MM)."""
    total = 0.0
    for line in lines:
        if line.strip():
            entry = json.loads(line)
            if str(entry.get("at", "")).startswith(month):
                total += float(entry.get("cost_usd") or 0)
    return round(total, 4)


def check_budget(count: int, per_agent: float, spent: float, cap: float) -> float:
    """Refuses a run whose worst case passes the monthly cap; returns that worst case."""
    worst = round(count * per_agent, 2)
    if spent + worst > cap:
        raise AgentError(
            f"{count} agents x ${per_agent:.2f} = up to ${worst:.2f}, and ${spent:.2f} is spent this month: "
            f"that passes the monthly cap of ${cap:.2f} (RAREBIT_AGENTS_MONTHLY_USD)"
        )
    return worst


# ---------------------------------------------------------------- issues, worktrees, settings, prompt


@dataclass(frozen=True)
class Issue:
    number: int
    title: str
    body: str


def branch_for(number: int) -> str:
    return f"agent/issue-{number}"


def pick_issues(issues: list[Issue], taken: set[int], count: int, wanted: list[int] | None = None) -> list[Issue]:
    """The oldest open tasks without an agent branch yet, or exactly the ones asked for."""
    free = [i for i in sorted(issues, key=lambda i: i.number) if i.number not in taken]
    if wanted:
        by_number = {i.number: i for i in free}
        missing = [n for n in wanted if n not in by_number]
        if missing:
            raise AgentError(f"not open with label {TASK_LABEL}, or already has a branch: {missing}")
        return [by_number[n] for n in wanted]
    if len(free) < count:
        raise AgentError(f"{count} agents asked, {len(free)} open {TASK_LABEL} issues without a branch")
    return free[:count]


def taken_numbers(ls_remote: str) -> set[int]:
    """Issue numbers that already have an agent/issue-N branch, from `git ls-remote --heads` output."""
    return {int(m) for m in re.findall(r"refs/heads/agent/issue-(\d+)$", ls_remote, flags=re.M)}


def render_prompt(template: str, issue: Issue) -> str:
    return (
        template.replace("{number}", str(issue.number))
        .replace("{title}", issue.title)
        .replace("{branch}", branch_for(issue.number))
        .replace("{body}", issue.body.strip() or "(no description)")
    )


def hidden_paths(main: Path, runs: Path, home: Path) -> list[str]:
    """What no agent command may read: every entry of the main checkout except the parts of .git that git
    needs to commit in a worktree (read from disk, so nothing here names what the checkout holds), the
    other runs' logs and settings, and the credentials in the home directory."""
    common = main / ".git"
    hidden = [str(p) for p in sorted(main.iterdir()) if p.name != ".git"]
    hidden += [str(p) for p in sorted(common.iterdir()) if p.name not in GIT_NEEDS]
    hidden.append(str(runs))
    hidden += [str(home / p) for p in HOME_SECRETS]
    return hidden


def agent_settings(worktree: Path, main: Path, runs: Path, home: Path) -> dict:
    """The settings every agent runs with (passed with --settings; ADR 0091). Two layers:
    Claude Code's permission rules decide which tools and commands run at all (anything not allowed is
    denied: dontAsk, no prompts), and the OS sandbox (bubblewrap) confines what those commands can read,
    write and reach, because `make check` runs code from the worktree that the agent may have edited."""
    common = main / ".git"
    # What an agent may run, and what it must never touch.
    permissions: dict = {
        "defaultMode": "dontAsk",  # headless: anything not allowed below is denied, with no prompt
        "disableBypassPermissionsMode": "disable",  # nothing can switch the checks off mid-run
        "allow": [
            "Read", "Glob", "Grep",  # read the code (the denies below keep it to the worktree)
            "Edit", "Write",  # change it (same limits)
            "Bash(make check)",  # the lint every commit needs (CLAUDE.md)
            "Bash(make cli)", "Bash(make game)", "Bash(make web)", "Bash(make bots)",  # each area's unit tests,
            "Bash(make validator)", "Bash(make native)", "Bash(make deploy)",  # none of them needs Docker
            "Bash(git status *)", "Bash(git diff *)", "Bash(git log *)", "Bash(git show *)",  # see its own work
            "Bash(git add *)", "Bash(git commit *)",  # record it locally: plat pushes, never the agent
        ],
        "deny": [
            "Bash(git push *)", "Bash(git remote *)", "Bash(git config *)", "Bash(git worktree *)",  # git stays local
            "Bash(gh *)",  # no GitHub (it holds no credential anyway)
            "Bash(aws *)", "Bash(kubectl *)", "Bash(terraform *)", "Bash(terragrunt *)", "Bash(helm *)",  # no infra (rule 2)
            "Bash(docker *)",  # the Docker socket is root on this machine
            "Bash(curl *)", "Bash(wget *)", "WebFetch", "WebSearch",  # no code or instructions pulled from the web
            "Bash(claude *)",  # a nested session could start with --bare, without the hooks
        ],
    }
    # The file tools aren't in the OS sandbox: they get the same main-checkout and credential limits.
    permissions["deny"] += [f"Read(/{main}/**)", f"Edit(/{main}/**)", f"Read(/{runs}/**)"]
    permissions["deny"] += [f"Read(~/{p}/**)" for p in HOME_SECRETS]
    return {
        "permissions": permissions,
        "blockReadsOutsideWorkingDirectories": True,
        "blockWritesOutsideWorkingDirectories": True,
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
                    "github.com",  # pre-commit's hook repositories (no credential reaches a sandboxed command)
                    "codeload.github.com",
                    "objects.githubusercontent.com",
                ],
            },
            "filesystem": {
                "denyRead": hidden_paths(main, runs, home),
                # The worktree is writable by default. Git writes objects and the agent's own refs into the
                # shared .git, never its hooks, config or info: those would run, or apply, outside the sandbox.
                "allowWrite": [
                    str(common / "objects"),
                    str(common / "refs" / "heads" / "agent"),
                    str(common / "logs"),
                    str(common / "worktrees" / worktree.name),
                    str(home / ".cache" / "pre-commit"),
                    str(home / ".cache" / "uv"),
                    str(home / ".cache" / "go-build"),
                    str(home / "go" / "pkg" / "mod"),
                    str(home / ".npm"),
                ],
                "denyWrite": [str(common / "hooks"), str(common / "config"), str(common / "info")],
            },
        },
    }


def agent_command(prompt: str, settings: Path, model: str, budget: float, max_turns: int) -> list[str]:
    """Headless Claude Code. Never --bare or --setting-sources: both would drop the user-level hooks."""
    return [
        "claude",
        "-p",
        prompt,
        "--model",
        model,
        "--settings",
        str(settings),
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


def agent_env(base: dict[str, str], tool_dirs: list[str], name: str, email: str) -> dict[str, str]:
    """A clean environment: no GitHub token, no AWS or cluster settings, the tools pinned in .mise.toml
    (without mise's [env], as in CI), and the App's bot as the commits' author."""
    keep = {k: base[k] for k in ("HOME", "USER", "LANG", "LC_ALL", "TZ", "TMPDIR") if k in base}
    return {
        **keep,
        "PATH": os.pathsep.join([*tool_dirs, base.get("PATH", "/usr/bin:/bin")]),
        "TERM": "dumb",
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_AUTHOR_NAME": name,
        "GIT_AUTHOR_EMAIL": email,
        "GIT_COMMITTER_NAME": name,
        "GIT_COMMITTER_EMAIL": email,
    }


# ---------------------------------------------------------------- one agent's result and its pull request


@dataclass
class AgentRecord:
    issue: int
    title: str
    branch: str
    worktree: str
    model: str
    started_at: str = ""
    finished_at: str = ""
    exit_code: int | None = None
    timed_out: bool = False
    result: str = ""  # Claude Code's result subtype: success, error_max_turns, error_max_budget_usd, ...
    cost_usd: float = 0.0
    turns: int = 0
    input_tokens: int = 0
    output_tokens: int = 0
    cache_read_tokens: int = 0
    commits: int = 0
    sha: str = ""
    dirty: bool = False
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
    usage = result.get("usage") or {}
    rec.result = str(result.get("subtype") or ("missing" if not result else ""))
    rec.cost_usd = float(result.get("total_cost_usd") or 0)
    rec.turns = int(result.get("num_turns") or 0)
    rec.input_tokens = int(usage.get("input_tokens") or 0)
    rec.output_tokens = int(usage.get("output_tokens") or 0)
    rec.cache_read_tokens = int(usage.get("cache_read_input_tokens") or 0)


def _ts(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def now_iso() -> str:
    return datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def pr_text(subject: str, body: str, rec: AgentRecord, run_id: str) -> tuple[str, str]:
    """The pull request's title and body: the agent's commit message, plus where it came from."""
    body = body.strip()
    if not re.search(rf"\b(closes|fixes|resolves)\s+#{rec.issue}\b", body, flags=re.I):
        body += f"\n\nCloses #{rec.issue}"
    minutes = 0.0
    if rec.started_at and rec.finished_at:
        minutes = (_ts(rec.finished_at) - _ts(rec.started_at)).total_seconds() / 60
    footer = (
        f"\n\n---\nOpened by `plat agents run` (run `{run_id}`) for #{rec.issue}: {rec.model}, {rec.turns} turns, "
        f"{minutes:.0f} min, about ${rec.cost_usd:.2f} at list price."
    )
    if rec.dirty:
        footer += " The agent left uncommitted changes; they are not in this pull request."
    return subject.strip()[:240], body.strip() + footer


def git(args: list[str], cwd: Path, env: dict[str, str] | None = None) -> str:
    return subprocess.run(["git", *args], cwd=cwd, env=env, capture_output=True, text=True, check=True).stdout


def credential_args() -> list[str]:
    """Git reads the token from AGENT_GIT_TOKEN in its own environment: never in argv, a URL or a file."""
    helper = '!f() { echo username=x-access-token; echo "password=$AGENT_GIT_TOKEN"; }; f'
    return ["-c", "credential.helper=", "-c", f"credential.helper={helper}"]


def check_worktree(main: Path, wt: Path, rec: AgentRecord) -> None:
    """Before anything is pushed: the worktree still belongs to this repository and sits on its branch."""
    common = Path(git(["rev-parse", "--path-format=absolute", "--git-common-dir"], wt).strip())
    if common.resolve() != (main / ".git").resolve():
        raise AgentError(f"{wt} no longer points at this repository's .git ({common})")
    branch = git(["symbolic-ref", "--short", "HEAD"], wt).strip()
    if branch != rec.branch:
        raise AgentError(f"{wt} is on {branch}, not {rec.branch}")


def publish(main: Path, wt: Path, rec: AgentRecord, run_id: str, repo: str, mint) -> None:
    """Push the agent's commits to agent/issue-N and open the pull request, as the agent App."""
    check_worktree(main, wt, rec)
    rec.commits = int(git(["rev-list", "--count", "origin/main..HEAD"], wt).strip() or 0)
    rec.dirty = bool(git(["status", "--porcelain"], wt).strip())
    if rec.commits == 0:
        rec.error = rec.error or "no commit: nothing to publish"
        return
    rec.sha = git(["rev-parse", "HEAD"], wt).strip()
    first = git(["log", "--reverse", "--format=%H", "origin/main..HEAD"], wt).split()[0]
    subject = git(["log", "-1", "--format=%s", first], wt)
    body = git(["log", "-1", "--format=%b", first], wt)
    token: Token = mint()
    env = {**os.environ, "AGENT_GIT_TOKEN": token.token, "GIT_TERMINAL_PROMPT": "0"}
    subprocess.run(
        ["git", *credential_args(), "push", f"https://github.com/{repo}.git", f"{rec.sha}:refs/heads/{rec.branch}"],
        cwd=wt,
        env=env,
        check=True,
        capture_output=True,
        text=True,
    )
    rec.pushed_at = now_iso()
    title, text = pr_text(subject, body, rec, run_id)
    gh_env = {**os.environ, "GH_TOKEN": token.token, "GH_PROMPT_DISABLED": "1"}
    out = subprocess.run(
        ["gh", "pr", "create", "--repo", repo, "--base", "main", "--head", rec.branch, "--title", title, "--body", text],
        env=gh_env,
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    rec.pr_url = out.splitlines()[-1] if out else ""
    m = re.search(r"/pull/(\d+)", rec.pr_url)
    rec.pr = int(m.group(1)) if m else None


def run_agent(cmd: list[str], cwd: Path, env: dict[str, str], log: Path, timeout_s: int) -> tuple[int, bool]:
    """One headless session, its stream-json in `log`; killed with its whole process group at the timeout."""
    with log.open("w", encoding="utf-8") as out:
        proc = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            return proc.wait(timeout=timeout_s), False
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
            return proc.returncode, True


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


def main_checkout(cwd: Path) -> Path:
    """The main checkout, also from a worktree: the parent of the shared .git."""
    common = subprocess.run(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
        cwd=cwd,
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    return Path(common).parent


def agents_root(main: Path) -> Path:
    """Worktrees, runs and logs live beside the main checkout, never inside it (CLAUDE.md, Worktrees)."""
    return main.parent / f"{main.name}-agents"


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
    """A `gh` call with the caller's own login (reads only: issues, variables)."""
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout


def gh_variable(name: str, repo: str) -> str | None:
    try:
        return gh_out(["variable", "get", name, "--repo", repo]).strip()
    except subprocess.CalledProcessError:
        return None


def open_tasks(repo: str) -> list[Issue]:
    raw = gh_out(["issue", "list", "--repo", repo, "--label", TASK_LABEL, "--state", "open",
                  "--json", "number,title,body", "--limit", "100"])
    return [Issue(int(i["number"]), i["title"], i.get("body") or "") for i in json.loads(raw)]


def tool_dirs(worktree: Path) -> list[str]:
    """The bin directories of the tools .mise.toml pins (mise's [env] is not applied, as in CI)."""
    subprocess.run(["mise", "trust", "--quiet", str(worktree / ".mise.toml")], check=True, capture_output=True)
    out = subprocess.run(["mise", "-C", str(worktree), "bin-paths"], check=True, capture_output=True, text=True).stdout
    return [line.strip() for line in out.splitlines() if line.strip()]


def run_agents(opts: RunOptions, echo, confirm) -> tuple[Path | None, list[AgentRecord]]:
    """Checks, then N agents at once; each publishes its pull request as soon as it finishes."""
    from concurrent.futures import ThreadPoolExecutor
    from threading import Lock

    env = dict(os.environ)
    main = main_checkout(Path.cwd())
    root = agents_root(main)
    if not llm_enabled(gh_variable("LLM_ENABLED", opts.repo)):
        raise AgentError("the repository variable LLM_ENABLED is not true: LLM use is switched off (the kill switch)")
    git(["fetch", "--quiet", "origin", "main"], main)
    remote = git(["ls-remote", "--heads", f"https://github.com/{opts.repo}.git", "agent/issue-*"], main)
    local = {int(p.name.split("-", 1)[1]) for p in (root / "agent").glob("issue-*") if p.name.split("-", 1)[1].isdigit()}
    chosen = pick_issues(open_tasks(opts.repo), taken_numbers(remote) | local, opts.count, list(opts.issues) or None)
    ledger = ledger_file(env)
    month = datetime.now(UTC).strftime("%Y-%m")
    spent = month_spend(ledger.read_text(encoding="utf-8").splitlines() if ledger.is_file() else [], month)
    cap = float(env.get("RAREBIT_AGENTS_MONTHLY_USD") or DEFAULT_MONTHLY_USD)
    worst = check_budget(len(chosen), opts.budget_usd, spent, cap)
    for i in chosen:
        echo(f"  #{i.number}  {i.title}")
    echo(f"{len(chosen)} agents ({opts.model}), each capped at ${opts.budget_usd:.2f} and {opts.max_turns} turns: "
         f"up to ${worst:.2f} at list price. Agents this month: ${spent:.2f} of ${cap:.2f}.")
    if opts.dry_run:
        return None, []
    confirm("Start them?")

    app_id, key = app_config(env)

    def mint() -> Token:
        return installation_token(opts.repo, app_jwt(app_id, key))

    first = mint()  # checks the App's permissions before any model call
    bot = github("GET", f"/users/{first.app_slug}%5Bbot%5D", first.token)
    name, email = bot_identity(first.app_slug, int(bot["id"]))

    run_id = datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ")
    run_dir = root / "runs" / run_id
    run_dir.mkdir(parents=True)
    records: list[AgentRecord] = []
    for issue in chosen:
        wt = root / "agent" / f"issue-{issue.number}"
        git(["worktree", "add", "--quiet", str(wt), "-b", branch_for(issue.number), "origin/main"], main)
        records.append(AgentRecord(issue.number, issue.title, branch_for(issue.number), str(wt), opts.model))
    dirs = tool_dirs(Path(records[0].worktree))
    template = (Path(records[0].worktree) / PROMPT_FILE).read_text(encoding="utf-8")
    run = {"run_id": run_id, "repo": opts.repo, "model": opts.model, "count": len(records),
           "budget_usd": opts.budget_usd, "max_turns": opts.max_turns, "started_at": now_iso(),
           "runner_fleet": gh_variable("RUNNER_FLEET", opts.repo) or "policy"}
    write_manifest(run_dir, run, records)
    lock = Lock()

    def one(rec: AgentRecord, issue: Issue) -> None:
        wt = Path(rec.worktree)
        settings = run_dir / f"settings-{rec.issue}.json"
        settings.write_text(json.dumps(agent_settings(wt, main, root / "runs", Path.home()), indent=2), encoding="utf-8")
        cmd = agent_command(render_prompt(template, issue), settings, opts.model, opts.budget_usd, opts.max_turns)
        log = run_dir / f"issue-{rec.issue}.jsonl"
        rec.started_at = now_iso()
        rec.exit_code, rec.timed_out = run_agent(cmd, wt, agent_env(env, dirs, name, email), log, opts.timeout_min * 60)
        rec.finished_at = now_iso()
        apply_result(rec, parse_result(log.read_text(encoding="utf-8", errors="replace")))
        with lock:
            ledger.parent.mkdir(parents=True, exist_ok=True)
            with ledger.open("a", encoding="utf-8") as f:
                f.write(json.dumps({"at": rec.finished_at, "run": run_id, "issue": rec.issue, "cost_usd": rec.cost_usd}) + "\n")
        try:
            publish(main, wt, rec, run_id, opts.repo, mint)
        except (AgentError, subprocess.CalledProcessError) as exc:
            detail = getattr(exc, "stderr", "") or str(exc)
            rec.error = f"publish: {detail.strip()[-400:]}"
        with lock:
            write_manifest(run_dir, run, records)
            echo(f"  #{rec.issue}: {rec.result or 'no result'}, ${rec.cost_usd:.2f}, {rec.turns} turns, "
                 f"{'PR ' + rec.pr_url if rec.pr_url else rec.error or 'no PR'}")

    by_number = {i.number: i for i in chosen}
    with ThreadPoolExecutor(max_workers=len(records)) as pool:
        for future in [pool.submit(one, r, by_number[r.issue]) for r in records]:
            future.result()
    run["finished_at"] = now_iso()
    write_manifest(run_dir, run, records)
    return run_dir, records


def clean_run(run_dir: Path) -> list[str]:
    """Removes a run's worktrees and local branches (the pushed branches and pull requests stay)."""
    data = load_manifest(run_dir)
    main = main_checkout(Path.cwd())
    root = agents_root(main)
    done = []
    for a in data["agents"]:
        wt = Path(a["worktree"])
        if root / "agent" not in wt.parents:
            raise AgentError(f"refusing to remove {wt}: not under {root / 'agent'}")
        if wt.exists():
            git(["worktree", "remove", "--force", str(wt)], main)
        subprocess.run(["git", "branch", "-D", a["branch"]], cwd=main, capture_output=True)
        done.append(a["branch"])
    return done
