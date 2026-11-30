# 0064. CI builds and tests the C++ code on Linux, Windows and macOS, each with its own CMake preset

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **`native/` ships for three OSes:** `rarebit-cli` is meant for developers on Linux, Windows and macOS (ADR 0030), and the presets (`native/CMakePresets.json`, ADR 0009) already have `linux-gcc`, `windows-msvc` and `macos-clang`.
- **Only Linux was built in CI** (`make native` on the `heavy-build` class). MSVC and clang builds were never verified.
- **CI installs its tools from `.mise.toml` with a hash-checked mise** (ADR 0044), and `.github/actions/mise-tools` did that on Linux only.

## Decision

**The `native` check is a matrix over Linux, Windows and macOS** (`.github/workflows/_build-native.yml`), each running the three steps `make native` runs, with its OS's preset, on the runner the policy picks for `heavy-build` on that OS: Linux on Incredibuild, Windows and macOS on GitHub-hosted runners (ADR 0005).
- **Linux and macOS:** CMake and Ninja at their `.mise.toml` pins. `mise-tools` installs mise on macOS arm64 too, checked against its release's SHA-256.
- **Windows:** the `windows-msvc` preset uses the Visual Studio generator, so the build needs no Ninja. It runs with the runner image's own CMake and MSVC, and the job prints their versions: an exception to ADR 0044 until `mise-tools` supports Windows.
- **No compiler cache:** nothing is restored from the Actions cache (ADR 0044), so every build is cold, as the runner measurements need anyway (ADR 0065).

## Alternatives considered

| Option | Why not |
|---|---|
| mise on Windows too | mise on Windows needs its zip unpacked and its paths converted from Git Bash; the Visual Studio generator needs nothing mise would bring |
| Windows on Incredibuild | Its Windows runner has 8 GB of memory against 16 GB, and MSVC needs memory (`ci/runner-policy.yaml`) |
| ccache through the Actions cache | A vendor runner can write cache entries whatever a workflow says (ADR 0044) |

## Consequences

- **Good:** a change that breaks MSVC or clang fails its pull request, not a release.
- **Bad / risks:**
  - **Windows builds with whatever CMake and MSVC the image has that week:** a runner image update can change them, and the job's log is where to look;
  - **three builds per native change,** the Windows one the slowest;
  - **the check runs on the policy's `heavy-build` runners, Incredibuild's on Linux.** That's fine for a check that holds no credentials. The signed `rarebit-cli` release builds will hold signing keys, so they need a class of their own in `github_only`, like `docker` and `tf-plan`.

## How we'll know it was right

- The matrix stays green on all three OSes, and a portability bug shows up as a red job, not as a user's report.
