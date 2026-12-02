# 0116. What `make check` needs inside an agent's sandbox: proxy credentials up front, whole tool folders and tflint's plugins re-opened, and a read-only end-of-file check for `.claude/`

- **Status:** accepted; supersedes ADR 0115 in part (only a tool's version folder re-opened)
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

After ADR 0115 an agent's session found its tools, but `make check` still failed there. Diagnostic sessions and the probe (#245) showed four causes, each on the sandbox's side:

- **git's proxy credentials.** In the sandbox, git reaches github.com through a local proxy that wants credentials on the first CONNECT and drops a connection that retries after a 407. Claude Code tells git so through `GIT_CONFIG_PARAMETERS`. pre-commit strips that variable before it runs git, so fetching its hook repository failed ("Proxy CONNECT aborted").
- **A version alias.** yamllint's virtualenv names its interpreter as `installs/python/3.14`, a symlink next to the version folder (`3.14.10`). ADR 0115 re-opens only the version folder.
- **tflint's plugin.** The AWS ruleset that `infra/.tflint.hcl` pins is in `~/.tflint.d/plugins`, which the sandbox hides, so `tflint --init` tried to download it from `api.github.com`, which isn't allowed.
- **A read-only `.claude/`.** The sandbox mounts the clone's `.claude/` read-only. `end-of-file-fixer` opens every file for writing, even one it won't change.

## Decision

- **`agent_env` sets `GIT_HTTP_PROXY_AUTHMETHOD=basic`,** which pre-commit's `no_git_env` keeps.
- **`allowRead` re-opens a pinned tool's whole folder, `installs/<tool>`,** with its version aliases, instead of one version's folder. Everything else in ADR 0115's rule stands: paths normalized, only install trees under home, nothing in or around a hidden path. A folder that is a symlink, or under one, is left out.
- **`allowRead` re-opens `~/.tflint.d/plugins` too** (`PLUGIN_DIRS`), when it's there, isn't a symlink and overlaps no hidden path. It holds plugin binaries, no credential.
- **`.claude/` gets its own end-of-file check,** `claude-end-of-file`, a pre-commit `pygrep` hook that only reads. It has the fixer's rule for LF files; for CR, `mixed-line-ending` fails what it lets through. `end-of-file-fixer` skips that folder, so every file still has exactly one of the two checks, for people, agents and CI alike.

## Alternatives considered

| Option | Why not |
|---|---|
| Skip the failing hooks in agent sessions (`SKIP=…`) | Agents would commit what `make check` rejects and find out in CI. A disabled check needs a reason the fix doesn't have |
| Leave `.claude/` out of `end-of-file-fixer` with no other check | 42 files would lose a check for everyone |
| Allow `api.github.com` for tflint | An API that can also write, for one download the machine already has |
| Re-open only the alias symlink | Whether Claude Code mounts a symlink or what it points at isn't documented; the folder doesn't depend on it |
| `http.proxyAuthMethod` in a git config file | pre-commit also strips `GIT_CONFIG_GLOBAL`, and the sandbox hides the home directory's config |

## Consequences

- **Good:** in a bubblewrap replay of a session's mounts, `make check` passes 27 of 27 hooks, also with no network at all. With the settings before this change the same replay fails on exactly the three hooks that failed in a live session.
- **Bad / risks:**
  - **The replay isn't Claude Code's sandbox.** A live session has to confirm it, with the mount options of the re-opened folders and a refused write into one: plat and the operator run binaries from them outside the sandbox. (The review read `--ro-bind` for `allowRead` in Claude Code 2.1.333's code, which isn't a live test.)
  - **Every version in a pinned tool's folder becomes readable, also one installed later.** For node and python that includes what the operator installed or configured globally in that version (`etc/npmrc` can hold a token; `lib/node_modules`; `site-packages`). On 2026-12-02 the review found one version per tool, no `etc/npmrc`, and nothing global but npm and pip. A token in a version's own config would be readable by sessions.
  - **A new tflint plugin version** has to be on the machine first (one `make check` outside the sandbox).
  - **`.claude/` files are checked, not fixed:** a person adds or removes the newline.

## How we'll know it was right

- An agent's `make check` passes in a live session, and its pull request's CI agrees.
