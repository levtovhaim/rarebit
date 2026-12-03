# 0117. tflint fails in an agent's session, stays on, and CI's run of it is the one that counts

- **Status:** accepted; supersedes ADR 0116 in part (that `tflint` passes in a session once its plugin folder is re-opened)
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- ADR 0116 re-opened tflint's plugin folder in the agents' sandbox. In a bubblewrap replay of a session's mounts, `make check` then passed 27 of 27 hooks. It named the replay's limit: a live session had to confirm it.
- **A live session didn't** (the control run of 2026-12-02, two agents, recorded in #159). In both, 24 hooks passed, then `tflint` failed: `tflint --init` found the plugin, and tflint couldn't talk to the plugin's process. The output was cut off there, so the last two hooks' results aren't known.
- **The cause, as far as it's known:** with only `socket(AF_UNIX)` blocked by a seccomp filter, and no model, tflint fails with the same error; without the block it passes. Claude Code's binary (2.1.333) contains such a filter. That was read in the binary, not traced in a live session. The replay had the mounts and no filter.

## Decision

- **The `tflint` hook stays on, for agents too,** and fails in their sessions. CI runs the same hook on every pull request, and `ci-ok` requires it, so nothing merges unchecked.
- **Unix sockets stay blocked in the sandbox.**
- ADR 0116's other fixes stand: the proxy credentials, the re-opened tool folders, and the read-only check for `.claude/`. So does the re-opened plugin folder, which lets `tflint --init` work offline.

## Alternatives considered

| Option | Why not |
|---|---|
| Allow Unix sockets in the sandbox | It would also open the Docker socket, which is as good as root on the machine |
| Skip `tflint` in agent sessions (`SKIP=tflint`) | A disabled check (CLAUDE.md rule 9), also for a change that breaks it |
| Remove the hook, and lint Terraform only in CI | People would lose it before a commit |

## Consequences

- **Good:** the sandbox stays as narrow as it was, and no check is off.
- **Bad / risks:**
  - **`make check` can't be green in an agent's session.** An agent may spend turns on a failure it can't fix; its prompt doesn't say so yet.
  - **A hook after `tflint` may be unread** when the output is cut off; CI runs them all.
- **Follow-ups:** none planned. If Claude Code changes its filter, run the control again.

## How we'll know it was right

- An agent's pull request whose session failed only at `tflint` passes `make check` in CI.
