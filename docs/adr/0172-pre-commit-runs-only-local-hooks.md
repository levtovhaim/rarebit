# 0172. pre-commit runs only local hooks, so it installs nothing outside mise.lock

- **Status:** accepted; closes ADR 0164's `pre-commit-hooks` follow-up
- **Date:** 2026-12-14
- **Deciders:** platform owner

## Context

- **CI installs every tool only from `mise.lock`** (ADR 0164): each download's URL and checksum, and for a pipx tool such as yamllint, its Python packages by hash in a sidecar under `.mise/locks`.
- **pre-commit still installed one thing itself.** The generic file checks (trailing whitespace, line endings, YAML, TOML and JSON syntax, merge markers, large files, private keys) came from the `pre-commit-hooks` repository, pinned by commit. For such a hook, pre-commit clones the repository and runs `pip install` into a virtualenv of its own, and pip resolves the package's dependencies at that moment: `ruamel.yaml` at whatever version PyPI serves, with no hash. That was the part of #88 the lock left open.
- **The same code is on PyPI.** `pre-commit-hooks` 6.0.0, the release our pinned commit is, has the same console scripts (`check-yaml`, `end-of-file-fixer`…), and mise's pipx backend can lock it the way it locks yamllint.
- **Everything else `make check` and CI install outside the lock has its own pin:** npm, Go and uv lockfiles with hashes, Terraform's provider lock files, base images by digest, Actions by commit, GoogleTest by `URL_HASH`. tflint downloads its AWS ruleset at `tflint --init`, by the version `infra/.tflint.hcl` pins, and verifies its checksum file against the ruleset's GitHub artifact attestation before it matches the download (its debug log: "Verified signature successfully", then "Matched checksum successfully").

## Decision

- **`pre-commit-hooks` 6.0.0 is a mise tool,** `pipx:pre-commit-hooks` in `.mise.toml`, locked in `mise.lock` with its uv sidecar: pre-commit-hooks, ruamel.yaml and tomli, each by sha256.
- **Every hook in `.pre-commit-config.yaml` is local** (`repo: local`) and runs what's already installed: `language: system` for the tools, `pygrep` for patterns. The nine generic checks keep their ids, entries, file types and arguments, taken from `pre-commit-hooks`' own `.pre-commit-hooks.yaml` at v6.0.0.
- **Two hooks check it,** on `.pre-commit-config.yaml` itself: they fail when it names a hook repository other than `local`, or a language that builds an environment of its own (python, node, golang and the like resolve packages at install time). Only `system`, `pygrep`, `script` (and their newer names, `unsupported` and `unsupported_script`) and `fail` pass. `local-hooks-only-parsed` reads the file as YAML with the locked `yq`, so a flow mapping, a quoted, anchored or tagged key, a merge key or a whole file in JSON is read as pre-commit reads it; `local-hooks-only`, a line pattern, stays for what YAML parsers disagree on, such as a duplicate key.
- **They catch a mistake, not an attack.** Whoever can edit this file can run any command through a `system` hook, and remove the checks in the same change: review of the file (it has a code owner) is the control for that. Agents can't change it (`plat`'s protected paths, ADR 0090).
- **CI's lint job installs `pipx:pre-commit-hooks`** with the other tools its hooks run, from the lock (`MISE_LOCKED=1`, ADR 0164).

## Alternatives considered

| Option | Why not |
|---|---|
| `additional_dependencies` with exact versions (`ruamel.yaml==0.19.1`) | Pins the version but not the file: pre-commit passes them to `pip install` as arguments, where no hash can go, so a replaced file installs. And a new dependency of ruamel.yaml would still resolve fresh |
| Keep the hook repository and give pip a constraints file with hashes | pre-commit has no setting for it; only an environment variable (`PIP_CONSTRAINT`) every machine and CI job would have to set, outside the lock and its checks |
| Write our own scripts for the nine checks | More code of ours to maintain for checks a well-known package already does; the package from the lock costs one line in `.mise.toml` |
| Drop the generic checks | They catch real mistakes (CRLF, a stray merge marker, an unparsable YAML or JSON file, a committed private key) before any other hook reads the files |

## Consequences

- **Good:**
  - every pre-commit hook's tool comes from `mise.lock`, by hash, the same in CI, on people's machines and in an agent's sandbox. What `make check` still takes from elsewhere: tflint's AWS ruleset, downloaded by `tflint --init` and checked as above (by its version and the publisher's attestation, not by a hash in this repository), and the shell, git and core utilities of the machine it runs on;
  - `make check` clones nothing and builds no virtualenv: no network for pre-commit itself, and agents no longer need GitHub through their proxy for it (ADR 0116's `Proxy CONNECT aborted` came from that clone);
  - a bump of these checks is a `.mise.toml` line and `mise lock`, reviewed like any other tool (`.claude/skills/dependency-versioning`).
- **Bad / risks:**
  - **The hooks' definitions are ours now.** Upstream's file types and stages no longer arrive with a bump: when `pre-commit-hooks` changes a hook's `types`, check its `.pre-commit-hooks.yaml` and copy the change.
  - **A system hook runs whatever is on `PATH` under that name.** On a machine without mise's tools on `PATH`, a check fails with "Executable `check-yaml` not found" (closed, not open), as yamllint or shellcheck already do.
- **Follow-ups:**
  - Pin tflint's AWS ruleset by checksum in this repository, as `mise.lock` does for the tools, so a re-published release asset can't be taken without a change here.
  - Playwright's browsers (`make e2e`, `make e2e-fake`) are downloaded by `playwright install` from its own servers, for the revisions the locked npm package names; whether that download is checked against a hash is a separate question from this lock.

## How we'll know it was right

- pre-commit's cache (`~/.cache/pre-commit`) holds no repository or environment after `make check`, in CI or locally.
- A pull request that adds a hook repository fails `local-hooks-only-parsed`, in block or flow style, and in block style `local-hooks-only` too.
- A tampered hash in the `pre-commit-hooks` sidecar fails the install, as for any locked tool.
