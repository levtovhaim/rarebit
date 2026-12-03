# 0120. The browser tests play a fake game server on Windows and macOS, and on Windows they run on Incredibuild

- **Status:** accepted; supersedes part of ADR 0005 (the `e2e` class on Windows) and part of ADR 0103 (its report job, now `report-on-main` for `native` and `e2e-fake`); adds to ADR 0061 (the push job loads the image artifact only when its sha256 is the one the build job gave)
- **Date:** 2026-12-03
- **Deciders:** platform owner

## Context

- **ADR 0119's browser tests play the whole local stack, and the stack is Linux containers** (`make up`: nginx, the web image, two game servers, Redis, the validator, Postgres). Hosted Windows runners, GitHub's and Incredibuild's, run Windows containers only, and hosted macOS runners have no Docker. So the suite runs on Linux only.
- **The engines are built per OS.** Playwright's WebKit on macOS is the port closest to Safari on an iPhone; its Windows builds of Chromium, Firefox and WebKit are what a developer on Windows runs. A page can render, time or fail differently on each. On a Windows 10 workstation, Playwright's Firefox build wouldn't start at all (`docs/runbooks/e2e.md`).
- **Incredibuild offers a Windows runner** (`incredibuild-windows-2022`, 4 vCPUs and 8 GB of memory, against 16 GB on GitHub's `windows-2022`). Its console also lists macOS labels, but a probe job on `incredibuild-macos-26` got no machine (run 47090295561, 2026-12-03).
- **GitHub's hosted macOS pool drops jobs**, which is why `native` runs macOS on `main` only (ADR 0103).

## Decision

**On Windows and macOS, the same suite (`tests/e2e`) plays a fake game server, `tests/fake-game`, instead of the stack. The new check `e2e-fake` runs it on Linux and Windows for every pull request that touches the tests, the fake, the web UI or the word lists, and on macOS too on `main`. Windows runs on Incredibuild.**

- **The fake** is one Node.js process with one dependency (`socket.io`, the game's major version). On one port it serves:
  - the built web UI the way `apps/web/nginx.conf` does, with the same security headers (a unit test reads them from `nginx.conf`), so a page that breaks its CSP fails here too;
  - the game's protocol (`apps/game/README.md` → Protocol) from memory: rooms, rounds with server deadlines, answers and resends, "did you mean", the vote, results, strikes, the end, resume with a new token, one seat per connection, and the rate and failed-join limits, with the scoring and round rules ported from `apps/game/src/rules.ts`;
  - an answer is valid when its key is a listed word's for the round's category and letter. The validator's spelling variants and typo matches, the word filter, Redis, several servers and draining are not covered (`tests/fake-game/README.md`). Tests that need them are tagged `@stack` and skipped against the fake.
- **One script runs it everywhere,** `tests/fake-game/run-e2e.sh` (`make e2e-fake` locally): it builds the web UI, starts the fake with the stack's short games (`--round-seconds 5 --rounds 2`), plays the suite with `E2E_TARGET=fake`, and stops the fake. It prints the machine and the whole machine's peak memory in use.
- **The Linux leg is the drift check.** On Linux the same suite plays both the stack (`e2e`) and the fake (`e2e-fake`) for any change to the tests or the web UI. A test that passes on one and fails on the other means the fake no longer plays like the game (or a test needs the `@stack` tag).
- **When it runs** (`ci/checks.yaml`): changes to `tests/e2e/`, `tests/fake-game/`, `apps/web/` or `data/categories/`. A change to the game alone doesn't run it: the fake doesn't run the game's code, and a protocol change the page sees changes `apps/web` too.
- **macOS on `main` and in manual runs only,** ADR 0103's pattern: the matrix has no macOS leg on pull requests and in the merge queue, so `ci-ok` never waits for macOS there. On `main`, a failed or cancelled `e2e-fake` opens an issue, "e2e-fake: the browser tests failed on main", or comments on the open one. The job that did this for `native` (`native-on-main`) is now `report-on-main` for both checks; native's issue title is unchanged.
- **Runners** (`ci/runner-policy.yaml`, class `e2e`):
  - **Windows: Incredibuild.** The job gets no AWS role, no `id-token`, no secrets and a read-only token, and the fake needs no Docker. Its first run (run 47104697418) waited 5 min 10 s for a machine and ran 1 min 42 s (the script 90 s: build 3 s, install 19 s, the suite 67 s); Chromium, Firefox and WebKit passed 7 of 7 each, with at most 3.6 GB of the 8 GB in use.
  - **What every job in a run holds:** the run's artifact token, a vendor runner's job too, and it can replace another job's artifact. So the push job loads an image only when its file has the sha256 the build job gave as an output (`_build-service.yml`), which no other job can set. The digests that preview and promote read are checked by format only: a replaced one can point at another image already in the repository, not at a new one.
  - **macOS: GitHub-hosted,** since no Incredibuild macOS runner has run a job. Moving it is one line, `e2e.macos: incredibuild`, after a probe has run on the label and it's added to the policy's `fleets` and `.github/actionlint.yaml`.
  - **Linux: Incredibuild,** the class's runner since ADR 0119; the fake's leg shares it.
- **Node:** on Linux and macOS, the `.mise.toml` pin through `mise-tools`. On Windows, where `mise-tools` doesn't run (ADR 0064), the same pin, read from `.mise.toml`, through `actions/setup-node` pinned by SHA with its package cache off. The cache rule (`ci/test-changed-checks.sh`, ADR 0044) allows that one shape of setup action and still fails any other.
- **Nothing secret:** the fake holds no secret and the job gets none, so a failed run uploads its report and traces as they are (`e2e-fake-<os>`, 7 days).

## Alternatives considered

| Option | Why not |
|---|---|
| The stack on Windows (WSL2 or Docker Desktop) | Hosted Windows runners run Windows containers only; nested virtualization for WSL2 isn't offered |
| The browsers on Windows or macOS playing a stack in another job, or a preview | Jobs can't reach each other; a preview needs AWS, a label and minutes to come up |
| The real game server on Windows, with an in-memory Redis | The game's rooms are Lua scripts in Redis and the validator needs Postgres and cgo: a stand-in Redis and validator is more code than a fake game, and still not the stack |
| Mocking the socket inside the page (Playwright's routing) | The page's own reconnect and resume need a real server, and per-test mocks drift faster than one fake that the Linux leg checks |
| Windows on GitHub-hosted runners | Twice the memory (16 GB), and it stays the fallback (`RUNNER_FLEET=github`, or the policy line). Incredibuild's Windows runner is the fleet being evaluated, and this job, which holds no credential and builds no image, is the first real workload to measure it with; the peak memory decides whether 8 GB is enough |
| No browser tests off Linux | iPhones run WebKit, and macOS's WebKit is its closest port; Windows is where a developer's browsers run |

## Consequences

- **Good:**
  - the UI is played in each engine's Windows build on every pull request that touches it, and in macOS's on `main`;
  - a page that breaks its CSP or a flow between two players fails on Windows too, without Docker;
  - the fake gives a quick local target with no stack: `make e2e-fake`.
- **Bad / risks:**
  - **the fake is a second implementation of the protocol.** The Linux drift check and the paths above catch what the page and the tests see; what only the validator decides (variants, typos, the filter) is tested on Linux only;
  - **Incredibuild's Windows machine has 8 GB** for three browsers and the build; the script prints the peak, and the policy line records it;
  - **Incredibuild's queue had two modes** on the day of ADR 0119 (about 10 to 45 s, or about 5 minutes), and the Windows job waits in the same queue;
  - **Node on Windows comes through `setup-node`,** checked only by HTTPS, not by a pinned hash as `mise-tools` checks its own download;
  - **a vendor job holds the run's artifact token** (above): a new job that trusts an artifact checks it against the producing job's output;
  - **a failure only macOS shows merges,** and `main` goes red until a follow-up fixes it, as for `native`.

## How we'll know it was right

- The Linux legs of `e2e` and `e2e-fake` agree: a disagreement is either drift in the fake, fixed in the same pull request, or a missing `@stack` tag.
- The Windows job's peak memory stays well under 8 GB, and its queue and run stay a small part of a pull request's wait.
- A macOS failure on `main` gets its issue and a fix, or is a dropped job that the next push runs green.
