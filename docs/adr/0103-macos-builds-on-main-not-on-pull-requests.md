# 0103. The macOS build runs on main and in manual runs, not on pull requests

- **Status:** accepted; supersedes part of ADR 0064 (the matrix on pull requests)
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **ADR 0064 builds `native/` on Linux, Windows and macOS for every change to it,** and `ci-ok`, the required check, waits for all three.
- **GitHub's hosted macOS pool drops jobs.** "Dropped" means a job queued for 15 to 45 minutes, then cancelled without ever getting a runner:
  - 18 of 42 empty jobs and 3 of 7 compiles on 2026-11-30 (`docs/benchmarks/ci-runner-findings.md`);
  - 1 of 12 `native (macos)` jobs in the bursts of 2026-12-01, where macOS alone stretched a burst of 10 pull requests from about 4 to 8.8 minutes (`docs/benchmarks/parallel-agents.md`);
  - twice on `main`'s own runs on 2026-12-01.

  None of these was a code failure. A pull request that waits for macOS can't merge until someone reruns the job.
- **clang rarely breaks what gcc and MSVC accept.** The code is C++20 with warnings as errors, built by three compilers, and two of them already gate every pull request.

## Decision

**On pull requests and in the merge queue, `native` runs on Linux and Windows. On pushes to `main` and in manual runs, it runs on macOS too** (`.github/workflows/ci.yml`).
- **Coverage stays daily:** `main` gets several pushes a day, promotion merges included, and each runs every check, so clang still builds and tests every change within hours of its merge.
- **A failure doesn't go unnoticed:** when `native` fails or is cancelled on `main`, the job `native-on-main` opens an issue titled "native: the build failed on main", or comments on the open one, with the run's link. It writes issues only (`issues: write`) and runs on the `gate` class, which never leaves GitHub-hosted runners.
- **`ci-ok` doesn't change:** on a pull request the matrix has no macOS leg, so there's nothing for it to wait for.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep macOS on every pull request | A capacity problem blocks merges: each dropped job needs a person to rerun it |
| Retry the macOS job automatically | A dropped job has already waited 15 to 45 minutes; a retry doubles that and still may not get a runner |
| macOS weekly only | A clang break could sit on `main` for a week; `main`'s pushes give daily coverage for the same runner time |
| A larger or self-hosted macOS runner | Costs money or a machine to run; the Free plan's hosted pool is what's available |

## Consequences

- **Good:**
  - pull requests merge without waiting on GitHub's macOS pool;
  - the slowest leg of `native` is gone from every pull request's critical path.
- **Bad / risks:**
  - **a change that breaks only clang merges,** and `main` goes red until a follow-up fixes it; the issue says so;
  - **`main`'s `ci-ok` can be red because macOS was dropped,** with nothing wrong in the code: the issue's comment names the result (`cancelled` versus `failure`);
  - **the signed `rarebit-cli` release builds** (ADR 0064's note) must still build macOS themselves, from their own workflow.

## How we'll know it was right

- No pull request waits on `native (macos)`.
- Each "native: the build failed on main" issue is either a real clang break, fixed by a follow-up, or a dropped job that the next push to `main` builds green.
