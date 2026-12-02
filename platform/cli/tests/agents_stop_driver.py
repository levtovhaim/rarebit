"""Runs the real `run_agents` with GitHub, git, Claude and publishing faked, for test_agents.py's stop tests.
Each agent's session is a Python process that sleeps, marked with argv[3], in its own process group (the
real run_agent, under the real backstop). argv: <scenario> <work dir> <marker>.

Scenarios:
  wait     sessions sleep 60 s; the test stops the run (a signal, or the file <work>/off for the switch)
  worker   as wait, with the real 30 s switch poll; once <work>/go exists, SIGTERM goes to a worker thread
  publish  sessions end at once; publishing issue 1 fails with a network error, the others publish
"""

import os
import subprocess
import sys
import urllib.error
from pathlib import Path

from plat import agents

scenario, work, marker = sys.argv[1], Path(sys.argv[2]), sys.argv[3]
work.mkdir(parents=True, exist_ok=True)
os.environ["XDG_STATE_HOME"] = str(work / "state")
os.environ["RAREBIT_AGENTS_HOME"] = str(work / "home")
os.environ.pop("RAREBIT_AGENTS_MONTHLY_USD", None)
if scenario != "worker":
    agents.SWITCH_POLL_S = 0.2
agents.gh_variable = lambda name, repo: ("false" if (work / "off").exists() else "true") if name == "LLM_ENABLED" else None
agents.open_tasks = lambda repo: [agents.Issue(n, f"task {n}", "") for n in (1, 2, 3)]
real_run = subprocess.run


def fake_run(args, **kwargs):
    if args[0] in ("claude", "git"):
        return subprocess.CompletedProcess(args, 0, "2.1.333 (Claude Code)\n" if args[0] == "claude" else "", "")
    return real_run(args, **kwargs)


agents.subprocess.run = fake_run
agents.app_config = lambda env: ("1", Path("/dev/null"))
agents.app_jwt = lambda app_id, key: "jwt"
agents.installation_token = lambda repo, jwt: agents.Token("t", "x", "slug")
agents.github = lambda *a, **k: {"id": 1}
agents.revoke = lambda *a, **k: None
agents.ensure_mirror = lambda layout, repo: None
agents.tool_dirs = lambda layout: ["/opt/fake-tools/bin"]
agents.git = lambda args, cwd, env=None: "{number}"


def make_clone(layout, number, home):
    path = layout.clone(number)
    path.mkdir(parents=True, exist_ok=True)
    return path


agents.make_clone = make_clone


def agent_settings(layout, number, home, tool_dirs=()):
    (work / f"tool-dirs-{number}").write_text(" ".join(tool_dirs), encoding="utf-8")  # what run_agents passed
    return {}


agents.agent_settings = agent_settings
seconds = "0" if scenario == "publish" else "60"
agents.agent_command = lambda *a: [sys.executable, "-c", f"import time; time.sleep({seconds})", marker]
agents.agent_env = lambda *a, **k: dict(os.environ)


def publish(layout, rec, *args):
    if scenario == "publish" and rec.issue == 1:
        raise urllib.error.URLError("502 from the token endpoint")
    (work / f"published-{rec.issue}").write_text("x", encoding="utf-8")


agents.publish = publish
if scenario == "worker":  # Linux may hand a process-wide signal to any thread: here, a worker
    import signal
    import threading
    import time

    def hit_a_worker():
        while not (work / "go").exists():
            time.sleep(0.05)
        worker = next(t for t in threading.enumerate() if t.name.startswith("ThreadPoolExecutor"))
        signal.pthread_kill(worker.ident, signal.SIGTERM)

    threading.Thread(target=hit_a_worker, daemon=True).start()

opts = agents.RunOptions(count=3, model="m", budget_usd=1.0, max_turns=5, timeout_min=10)
print("running", flush=True)
try:
    agents.run_agents(opts, lambda line: print(line, flush=True), lambda q: None)
except agents.AgentError as exc:
    print(f"refused: {exc}", flush=True)
    sys.exit(3)
