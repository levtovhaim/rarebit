# 0115. The agents' sandbox re-opens only the pinned tools' install folders, and an empty alternates file is the sandbox's own

- **Status:** accepted; corrects ADR 0091's reads point (what the sandbox hides) and supersedes its seeded pre-commit cache
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

The first live run of `plat agents run` (#159) found three things the tests couldn't, because each sits between plat and Claude Code's sandbox:

- **The sandbox hides the whole home directory.** Inside a session, `/home` is an empty tmpfs. The clone, the agent's caches, a few of Claude Code's own paths and `~/.config/git/ignore` are bound back in (read from `/proc/self/mountinfo` inside a session). ADR 0091 expected the sandbox to hide only what `denyRead` names. Every tool mise installs under `~/.local/share/mise` was therefore missing: `make check` failed with `pre-commit: command not found`, and `make cli` with `uv: command not found`. The PATH plat gave the session was right.
- **The copied pre-commit cache didn't work in the sandbox.** ADR 0091 seeded each agent's pre-commit cache with a copy of the operator's. pre-commit's database and its hook environments name absolute paths under the operator's home, which the sandbox hides, so `make check` failed with `InvalidManifestError` (`…/.cache/pre-commit/repo…/.pre-commit-hooks.yaml is not a file`).
- **The sandbox leaves an empty `.git/objects/info/alternates` in every clone,** next to a `.claude-sandbox-noreplace/` folder. It's a write guard: a session can't create a real one. plat refused any clone that has the file, so it refused every agent's work.
- **The agents chained commands** (`cd x; ls; grep …`, `a && b`). Under `dontAsk`, one refusal made an agent conclude that Bash was off, and it stopped without committing. `git add -A` also fails on the sandbox's placeholder files (`.bashrc`, `.gitconfig`, `.claude/…`).

## Decision

- **`sandbox.filesystem.allowRead` re-opens, read-only, the install folder of each tool on the session's PATH** (`tool_read_roots`):
  - only `<home>/…/installs/<tool>/<version>`: for a bin directory under it, that version's folder (a tool's `lib` and `share` sit next to its `bin`);
  - each path is normalized first, so `..` can't climb back to home or above it;
  - nothing else under home, nothing outside it (visible anyway), and no folder that is, holds or sits inside a hidden path.

  The tools are the ones `main`'s `.mise.toml` pins (ADR 0091), and no re-opened folder holds a credential (checked by file name across all 35). Writes stay as before: the clone and the agent's caches.
- **plat fetches only from a clone whose `.git` is still its own.** plat's git reads that `.git` outside the sandbox. A clone is refused when:
  - it has `commondir` or `gitdir` (either points git at another repository's refs, objects and config);
  - its `objects` or `objects/info` is a symlink or not a directory;
  - its alternates file isn't the empty one;
  - its `.git/config` differs from the digest plat recorded when it made the clone (kept in the run's folder, which no session can read).

  This closes a bypass the review of this change found: an empty placeholder plus `commondir` pointing at a folder with a real alternates file made the fetch copy objects from another repository.
- **Each agent's pre-commit cache starts empty.** pre-commit clones its hook repositories and builds their environments itself, inside the sandbox: github.com and PyPI are on its network allowlist (ADR 0091). That's about a minute on an agent's first `make check`. Its zipapp unpacks into `~/.cache/pre-commit-zipapp`, which inside the sandbox is the empty, writable home it mounts, so it unpacks again for each command, which takes a few seconds.
- **Only a real alternates file refuses a clone.** An empty regular file borrows nothing and passes. A single byte of content, a symlink, or anything but a regular file still refuses.
- **The prompt says how to run commands:**
  - the allowed ones, one per call, from the repository's root, with no `;`, `&&`, `|` or `cd`;
  - a refusal applies to that one command only;
  - add files by name.

## Alternatives considered

| Option | Why not |
|---|---|
| Re-open the whole home directory, or `~/.local/share` | The sandbox hiding home is a good default: credentials, history and the operator's other projects stay out of reach. The tools need only their own folders |
| Re-open all of mise's folder (`~/.local/share/mise`) | Also holds mise's state and cache. The pinned versions' folders are all a session runs |
| Install the tools inside each clone | Hundreds of MB per agent, and a second copy of the pins to keep in step |
| Keep seeding pre-commit's cache, and rewrite the paths in its database | The hook environments (virtualenvs) name their own absolute paths too. A copy isn't relocatable |
| Accept any alternates file that names no existing path | Its content would still be parsed by git at fetch time. Empty is the only form that's both harmless and what the sandbox writes |
| `excludedCommands` (run `make` outside the sandbox) | `make check` runs repository code the agent may have edited: it's exactly what the sandbox is for (ADR 0091) |

## Consequences

- **Good:** an agent's `make` targets find the pinned tools, and its committed work can be published. The sandbox still hides everything else in the home directory, more than `denyRead` names.
- **Bad / risks:**
  - **A tool that reads files from elsewhere under home** (a global config, a cache outside the agent's own) fails inside the sandbox. The agent's caches are set by `agent_env`; anything else shows up as a failed check in a run, and goes into `allowRead` only after a review.
  - **The prompt is read from `main`,** so a prompt change reaches agents only once it's merged.
  - **The infrastructure CLIs are among the re-opened tools** (aws-cli, kubectl, terraform, helm, gh and others pinned in `.mise.toml`). Code that `make` runs could start them, which gets past the permission layer's deny-by-name.
    - Today they hold no credential inside the sandbox (home is empty, the environment is cleaned), and the network allowlist reaches no cloud API.
    - Re-opening only what the agents' make targets need is a follow-up.
  - **That the re-opened folders are read-only rests on Claude Code's `allowRead`.** A live run will record the mount options and a refused write into one of them. plat's own `gitleaks` runs from those folders outside the sandbox.

## How we'll know it was right

- In a live run, `make check` and `make cli` run in an agent's session, and its committed work becomes a pull request opened by the agent App.
- `/proc/self/mountinfo` in a session shows `/home` as tmpfs, with the pinned tools' folders bound read-only.
