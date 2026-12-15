# 0180. tflint's AWS ruleset is a mise tool

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner
- **Supersedes in part:** [0172](0172-pre-commit-runs-only-local-hooks.md) (tflint's ruleset as the one download `make check` makes), [0116](0116-what-make-check-needs-inside-an-agents-sandbox.md) ("tflint's plugin" in `~/.tflint.d`)

## Context

`make check`'s tflint hook ran `tflint --init`, which downloaded the AWS ruleset (`tflint-ruleset-aws`) that `infra/.tflint.hcl` named by version, from GitHub, into `~/.tflint.d/plugins`. tflint checked the download against the release's checksum file and that file's signature, but nothing in this repository fixed which bytes the version meant: a re-published release asset that passed that check would have been taken, and the bytes a machine fetched first were trusted from then on. It was the one tool `make check` installed outside `mise.lock` (ADR 0172), it needed GitHub at the first run on each machine, and an agent's sandbox, which doesn't allow that, needed the operator to run `make check` first (ADR 0116).

## Decision

- **The ruleset is a mise tool:** `github:terraform-linters/tflint-ruleset-aws` 0.50.0 in `.mise.toml` (no aqua package exists), its URL and checksum for the five platforms in `mise.lock`, installed only from the lock in CI (ADR 0164). The checksums match the release's `checksums.txt`, whose attestation (signed by the publisher's `release.yml` at tag v0.50.0) verified on 2026-12-14; a bump verifies the new release's the same way before `mise lock` (the comment in `.mise.toml`).
- **tflint loads it from mise's install:** `infra/.tflint.hcl` no longer names a source or version, so `tflint --init` has nothing to download; the hook points `TFLINT_PLUGIN_DIR` at the folder the ruleset is installed in, and fails with a message when it isn't on `PATH` or the first copy on `PATH` isn't in a mise install folder. The version is in `.mise.toml` only.
- **CI's lint job installs it** with the other tools its hooks run, and no longer gives `make check` the run's token: the download was the only reason it had one.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep `tflint --init`, as before | Its bytes are fixed by the publisher's release, not by this repository, and every fresh machine reaches GitHub for it |
| Pin it with tflint's `signing_key` | Still a signature checked once, at download time, with no checksum here: it fixes who signed the bytes, not which bytes the version means |
| Commit the ruleset's binaries | Four platforms' binaries in git, outside the update path every other tool has |

## Consequences

- **Good:** every tool and plugin `make check` runs is in `mise.lock`, by checksum; tflint downloads nothing; an agent's sandbox gets the ruleset with the other re-opened tool folders, so `~/.tflint.d` isn't needed.
- **Bad / risks:**
  - The ruleset's version is in `.mise.toml`, not next to the rules it brings: a bump is a `.mise.toml` line and `mise lock`, reviewed like any tool.
  - A machine without `mise install` fails the hook, with that message (the runbooks' rows).
- **Follow-ups:** plat still re-opens `~/.tflint.d/plugins` for agents (ADR 0116's `PLUGIN_DIRS`); it can be dropped.

## How we'll know it was right

- `make check` passes with an empty home directory: no `~/.tflint.d`, no download.
- A file the AWS ruleset rejects (an invalid instance type) fails the hook.
