# 0066. `plat`, the platform's command line, is Python with Typer, its dependencies locked by uv with a rolling 7-day floor

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **The platform needs one command line** for what people and CI do around it: measurements now, `env up/down`, `status` and `doctor` next, `new-service` later (CLAUDE.md → Architecture).
- **Its commands mostly call other tools** (`gh`, `aws`, `terragrunt`, `kubectl`) and read their JSON: glue, not computation.
- **Every dependency follows the 7-day rule** (`.claude/skills/dependency-versioning`), transitive ones included.

## Decision

**`platform/cli`: a Python package (`plat`), with Typer for its commands, run with `uv run plat …`.**
- Python and uv are the `.mise.toml` pins; the build backend is `uv_build`, pinned.
- Direct dependencies pinned exactly in `pyproject.toml`, everything else in `uv.lock`.
- **The 7-day floor is in the project:** `[tool.uv] exclude-newer = "7 days"`, a rolling window uv records in the lock (`exclude-newer-span = "P7D"`), so nothing resolves to a version younger than a week, transitive ones included.
- Logic as plain functions tested with pytest (`make cli`, the `cli` check); commands as thin Typer wrappers.

## Alternatives considered

| Option | Why not |
|---|---|
| Bash | Fine for `platform/env.sh`, but JSON from APIs, statistics and tests get hard to keep right |
| Go | A compiled binary to release for every OS, for glue that calls other CLIs |
| Click alone | Typer builds on Click with type hints and less code per command |

## Consequences

- **Good:** one place for platform commands, tested without the cloud; the dependency floor is enforced by the tool, not by review.
- **Bad / risks:** a Python runtime on every machine that runs `plat` (mise provides it); a lock resolved today can't pick up a security fix younger than 7 days without a dated `exclude-newer` override, which the skill's security exception allows.

## How we'll know it was right

- `plat env`, `status` and `doctor` land in the same package without changing its layout, and `make cli` stays quick.
