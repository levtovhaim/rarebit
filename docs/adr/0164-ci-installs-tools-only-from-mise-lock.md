# 0164. Every tool's download is locked in mise.lock, and CI installs only from it

- **Status:** accepted; supersedes ADR 0057's per-platform helm-unittest checksums in `.mise.toml`, and closes ADR 0044's `mise.lock` follow-up
- **Date:** 2026-12-12
- **Deciders:** platform owner

## Context

- **A version pin isn't a content pin.** `.mise.toml` pins each tool's version (ADR 0003), and CI installs those pins with mise (ADR 0044). Until now each install looked up the download URL and the checksum again, from the aqua registry, the publisher's checksum file or GitHub's digest of the uploaded file.
- **GitHub release files can be replaced.** A publisher, or anyone holding their token, can upload a new file under the same release and name. GitHub's digest follows whatever is uploaded, and so does a checksum file in the same release. A check against either catches a broken download, not a replaced one.
- **Some tools have a signature check, most don't.** mise checks a publisher's signature or attestation where the tool's registry entry defines one: GitHub attestations for actionlint, gh, zizmor, hadolint, jq, Python, tflint and uv; cosign for yq, kube-linter and trivy. The other 23 tools downloaded from releases only had their checksum compared with a value fetched at the same time, and yamllint's Python packages were whatever pip resolved.
- **helm-unittest was the one exception.** ADR 0057 pinned its checksum per platform in `.mise.toml`, taken from its GPG-signed checksum file, because mise doesn't check its signatures.
- **A partial lock doesn't work.** With mise 2026.11.9, installing a tool that isn't in `mise.lock` writes it into the file (ADR 0057, #88). The working tree then changes on every install, and an image built from it gets a `-dirty` tag.
- **What mise 2026.11.9 and 2026.11.10 offer** (both tested for this decision):
  - `mise lock` writes `mise.lock` (format 4) with each tool's URL and checksum for each platform asked for, without installing anything. For a tool with a signature check, it downloads each file and checks it as it locks (here: every such tool but Python).
  - An install takes the URL and checksum from the lock whenever the lock has the tool, and fails on a checksum that doesn't match, with or without `MISE_LOCKED`.
  - `MISE_LOCKED=1` also refuses a tool or a platform the lock doesn't hold, instead of looking it up.
  - A tool installed through pipx gets its Python packages locked too: a `uv.lock` with every wheel's hash, in a sidecar folder under `.mise/locks/`, whose digest the lock holds.

## Decision

**`mise.lock` holds every tool in `.mise.toml`,** for linux-x64, linux-arm64, macos-x64, macos-arm64 and windows-x64, as `mise lock` writes it.
- **No windows-x64 entry for two tools.** mise has no Windows download of aws-cli or pre-commit through their packages, and `mise lock` says so ("not available for windows-x64; it will not install there"). Nothing installs either on Windows: Windows CI jobs use the runner's own tools (ADR 0064), and on a Windows machine the toolchain runs in WSL.
- **yamllint's Python packages are locked** in `.mise/locks/pipx-yamllint/<version>/`: pyyaml and pathspec, each with its hashes.
- **helm-unittest's checksums move** from `.mise.toml` into the lock, with the same values.

**CI installs only from the lock.** Every CI install of a mise tool goes through `.github/actions/mise-tools/install-tools.sh`. It:
- refuses to start without `mise.lock`;
- refuses to start if mise reads any config file besides `.mise.toml` there (`mise config ls`). A committed `mise.local.toml`, a `mise.<env>.toml` loaded through `MISE_ENV` or `.miserc.toml`, `.tool-versions` or `.config/mise.toml` pins tools of its own. Each can bring a lock of its own (`mise.local.lock`), which `MISE_LOCKED=1` accepts just the same;
- installs with `MISE_LOCKED=1`, which the action's step sets as well, so its other mise commands run locked too;
- never tries again an install that failed because the lock or a sidecar doesn't hold a tool or platform, or because a locked package graph was edited, as it already doesn't for a failed checksum or signature;
- fails if the install changed `mise.lock`.

Its callers are `_make.yml`, `_build-service.yml`, `_tf-plan.yml`, `_build-native.yml` (Linux and macOS), `_e2e-fake.yml` (Linux and macOS), `runner-edge.yml` and `teardown.yml`. The sparse checkouts among them list `mise.lock`. A change to `mise.lock` or `.mise/` runs every check, as a change to `.mise.toml` does (`ci/checks.yaml`).

One CI install of a pinned tool doesn't come from the lock: `_e2e-fake.yml` on Windows installs Node with `actions/setup-node` at `.mise.toml`'s version (Windows jobs don't use mise, ADR 0064). That job holds no credential beyond its read-only token, and it runs the fake game and browsers only.

**A version bump regenerates the lock in the same pull request** (`.claude/skills/dependency-versioning`). For a tool without a signature check, the new checksums are checked against the publisher's signature first, where the publisher signs them; otherwise they are compared between two sources. `/mise.lock` and `/mise.*.lock` have a code owner, as `/.mise/` already had, and so do `/.miserc.toml` and `/.miserc.*.toml`. `plat agents` doesn't publish an agent's commit to the lock, its sidecars or any other mise config or lock file (ADR 0090's protected paths).

**People's machines** keep plain `mise install`. It still takes each tool's URL and checksum from the lock, and fails on a mismatch. It doesn't refuse a tool the lock doesn't hold, so it keeps working while a bump is being made.

## How the first lock was checked

- **Locked twice, the same answer.** The lock was made twice: once as `mise lock` does by default, and once with mise's own versions service off (`MISE_USE_VERSIONS_HOST=0`). All 168 URL and checksum pairs were identical (32 tools on 5 platforms, aws-cli and pre-commit on 4; yamllint's entry points to its sidecar instead).
  - For the 84 entries of the 17 tools whose checksums came from that service (`checksum_source = "mise-versions"`), that's a second source: the second run read them from the publishers' releases.
  - The other 84 came from the publisher both times, so the second run added no source for them. Of these, 55 belong to the 11 tools whose entries name a signature or attestation (below). The other 29 belong to aws-cli, Go, Helm, kubectl, Node.js and Terraform, downloaded from their publishers' own hosts. Those publishers sign their downloads, but those signatures weren't checked for this lock.
- **helm-unittest:** all five checksums equal the values pinned on 2026-11-30 from its GPG-signed checksum file. That held with no checksum left in `.mise.toml` too, so the lock didn't just copy the old pins.
- **Signature checks:** mise downloaded and checked the 50 files of 10 tools as it locked them (actionlint, gh, hadolint, jq, kube-linter, tflint, trivy, uv, yq, zizmor; "lock-time provenance verification" in its output).
- **The other 24 are trusted on first use** (35, less those 10 and helm-unittest): the 22 tools without a signature check, Python (its entries name GitHub attestations, but mise didn't download its files to check them as it locked), and yamllint's packages (their hashes come from PyPI). Their checksums are what was served on 2026-12-11. Before this change, every install trusted whatever was served at that moment. Now a file replaced after that day fails the install.

## Alternatives considered

| Option | Why not |
|---|---|
| Pin each tool's checksums in `.mise.toml`, as for helm-unittest | 35 tools on 5 platforms by hand: the lock, without the tool that writes and refreshes it |
| Lock only the tools without a signature check | Installing any other tool writes it into the lock (#88), so the tree changes on every install, and `MISE_LOCKED` can't be on |
| Generate the lock in each CI run | It would resolve everything again on every run, which is what the lock is there to stop |
| `MISE_LOCKED=1` on people's machines too (`locked = true` in `.mise.toml`) | A bump in progress couldn't install until the lock is regenerated, and the lock's checksums are enforced without it. CI is where a stale lock must fail, and it does |

## Consequences

- **Good:**
  - a release file replaced after the lock was made fails the install, in CI and on people's machines alike, instead of running;
  - a tool or platform missing from the lock fails CI at once, with the fix in the message, instead of being resolved fresh;
  - a bump's diff shows every download URL and checksum that changed, and the lock has a code owner;
  - yamllint's dependencies are pinned by hash, one of the two transitive gaps ADR 0044 listed.
- **Bad / risks:**
  - **Every bump needs `mise lock`.** `mise lock <tool>` looks up that tool only; locking every tool from nothing took about 2.5 minutes. A lock made by another mise version may be written differently, and CI fails if its install changes the lock: regenerate with the mise version CI uses.
  - **Renovate's pull requests for a mise tool** (ADR 0063) change `.mise.toml`. Unless one also regenerates `mise.lock`, CI fails on the lock until someone runs `mise lock` on its branch and checks the new checksums as the skill says. That step is the review the lock is for.
  - **The first lock is trust on first use** for 24 of the 35 tools (above). From now on, the skill checks the publisher's signature at each bump, where one exists.
  - **macOS installs from the lock first run on `main`.** macOS legs run there only (ADRs 0103, 0120). Their entries were checked like every other platform's, and a failure on `main` opens the usual issue (ADR 0132).
  - **The lock is long:** about 1,100 lines, generated, and reviewed by its diff.
  - **The pre-commit hooks' own environments are still resolved by pre-commit itself** (the `pre-commit-hooks` repository's Python packages). They're outside mise, so outside this lock (#88).
  - **Node on Windows CI** comes from `actions/setup-node`, not from the lock (above).
- **Follow-ups:**
  - pin the `pre-commit-hooks` environment's Python packages, the part of #88's comment this lock doesn't cover;
  - the first macOS run on `main` installs from the lock (ADR 0103);
  - check the Node that `_e2e-fake.yml` installs on Windows against the lock's windows-x64 checksum.

## How we'll know it was right

- No CI install changes `mise.lock`, and no image gets a `-dirty` tag from it.
- A bump that forgets `mise lock` fails CI with the lock's message, not with a fresh download.
- If a publisher replaces a release file, CI fails with a checksum mismatch, and the runbook (`docs/runbooks/ci-checks.md`) says what to do.
