# 0170. The permission gate reads chains of reads, and aws as text

- **Status:** accepted
- **Date:** 2026-12-13
- **Deciders:** platform owner
- **Supersedes in part:** [0006](0006-agent-permission-gate.md) ("one plain read-only call")

## Context

ADR 0006's gate allowed one plain read-only `aws` or `gh api` call and asked for anything else that mentioned `aws` or `gh api`. In real runs, unattended sessions stopped for hours on commands that only read:

- `cd <worktree> && gh api "…?created=>=…&per_page=100" --jq …`: a `cd` in front, and `>` and `&` inside a quoted URL;
- `gh api … | sort | grep … ; gh api …`: two reads joined by `;`, and `sort` not on the filter list;
- `git log … | grep -inE '…|aws' | head`: `aws` only as a grep pattern.

A prompt with nobody at the keyboard waits until someone answers it, so a false "ask" costs the whole run.

## Decision

The gate judges each command on the line, split on `;` and `&&`:

- **A read:** a read-only `aws` call (the same policy as ADR 0006) or a `gh api` GET, optionally piped into text filters: `jq`, `head`, `tail`, `wc`, `grep`, `tr`, `cut`, `column`, `uniq`, and `sort` without long options (`--compress-program` runs a program).
- **Text:** a pipe of programs that never run their arguments (the filters, `cat`, `ls`, `git log`/`show`/`diff`/`status`), where `aws` is only a pattern or a file name. A line of text only gets no decision from the gate (normal rules).
- **A `cd`** to one literal path inside `D:/repos/rarebit` or `D:/repos/rarebit-agents` (also as `/d/...` and `/mnt/d/...`), without `..`.

A line whose commands are all reads, text or such a `cd`, with at least one read, is allowed. Anything else that mentions `aws` or `gh api` asks, as before: writes, `gh api` with a method, header or body flag, `$`, backticks, redirects, `&`, `||`, `( )`, `@`, newlines, `sed` and `awk` (both can run commands), `git -c`.

Quoted text is judged by its quotes. A `'...'` literal, and a `"..."` literal without `$`, backtick or backslash, is emptied before the line is split, so a `;` or `>` inside quotes no longer asks. A quoted literal that starts with `-` becomes a token the `aws` check refuses, and a backslash in an `aws` or `gh api` call asks. This closes three ways the old gate let an option past its read check: `'--with-decryption'`, `"--with-decryption"` and `\--with-decryption`.

## Consequences

- Last night's three stuck reads pass without a prompt; the tests replay each shape (`.claude/hooks/test-readonly-gate.sh`, 102 rows).
- `sed -i` and other editors still ask when the line mentions `aws`: sessions edit files with the Edit tool.
- The gate still stops honest mistakes; it is not a security boundary (ADR 0006). The boundary stays the AWS role and GitHub token a session holds.
- A prompt still blocks an unattended run when a command really needs one. Denying instead of asking during unattended runs is a separate decision.
