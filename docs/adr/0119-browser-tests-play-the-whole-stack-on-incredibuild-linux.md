# 0119. The browser tests play the whole local stack, and on Linux they run on Incredibuild

- **Status:** accepted; supersedes part of ADR 0005 (the `e2e` class on Linux)
- **Date:** 2026-12-03
- **Deciders:** platform owner

## Context

- **Nothing tested the web UI in a browser.** `make web` runs its unit tests and `make smoke` plays a game with bots over the game's WebSocket protocol, so a page that renders blank, a label that moved, or a Content-Security-Policy that blocks the page's own assets (ADR 0029) reached `main` unnoticed. ADR 0029 already counted on browser tests to catch CSP violations.
- **The players are on phones,** in three browser engines: Chromium (Android), WebKit (every browser on iOS) and Gecko (Firefox).
- **A game takes two players.** The flows that break are the ones between them: the room code one shows and the other types, both seeing the same round, the results of both answers, a reload that must keep the seat.
- **ADR 0005 put `e2e` on GitHub-hosted runners on every OS,** as "short browser runs", before any test existed. A run that plays the real stack is not short: it builds three images first.
- **ADR 0104's rule** sends a Linux check to Incredibuild when its median run on GitHub-hosted Linux is past about 90 seconds, the break-even with an Incredibuild machine's start-up.

## Decision

**The browser tests (`tests/e2e`, Playwright) play the stack that `make up` starts: nginx, the web image, two game servers, Redis, the validator and Postgres. On Linux, CI runs them as the `e2e` check on Incredibuild.**

- **What they cover,** two players in two browser contexts, on a phone's screen, in Chromium (Pixel 7), Firefox (with the same viewport) and WebKit (iPhone 15):
  - the page is Hebrew and right-to-left, and the parts that must stay left-to-right (the room code, the code field, the name) do;
  - a private room: the host opens it, the guest joins by its code, only the host may start;
  - a round: both see the same letter and category and a timer that counts down, and both answer a word from `data/categories`;
  - the results say each verdict in words and a mark, not by colour alone, and the game ends with the ranking and its winners;
  - a reload in the middle of a round keeps the same seat and the answer already sent;
  - a wrong first letter is refused, with a strike, by the validator's own rule;
  - on every page, no CSP violation and no uncaught error.
- **The real stack, not a stand-in:** the web image with its nginx and its headers, the game's rooms in Redis across two servers, and the validator's rules on the word lists. A test tagged `@stack` needs the validator's verdicts; `E2E_TARGET=fake` skips those, for a lighter target.
- **Short games:** CI starts the stack with `RAREBIT_ROUND_SECONDS=5 RAREBIT_MAX_ROUNDS=2`. No retries: a flaky test fails the check and is fixed or quarantined by an issue (`docs/runbooks/e2e.md`).
- **The check** (`ci/checks.yaml`) runs when a change touches the tests, the web UI, the game, the validator, `native/`, `compose/` or the categories. It runs `make up e2e` through `_make.yml`, like every other check, and `ci-ok` waits for it.
- **On Linux it runs on Incredibuild** (`ci/runner-policy.yaml`, `e2e.linux`). The run builds the validator, game and web images and then drives three browsers, past the break-even of ADR 0104.
  - **It holds no credential:** no AWS role, no `id-token`, a read-only `GITHUB_TOKEN` and no secrets. The images it builds stay on the runner; pushing images stays in the `docker` class, which never leaves GitHub-hosted runners (ADR 0005).
  - **No cache,** as for every check (ADR 0044): each run builds from the pinned base images.
- **A failure uploads the HTML report and the traces** for 7 days (`_make.yml`'s `report-paths`). The only secret the stack has is its random Postgres password in `compose/.env`; `make e2e` scans the report and traces for it, archives inside them included, and deletes them if it's there.
- **Windows and macOS follow in ADR 0120.**

## Alternatives considered

| Option | Why not |
|---|---|
| Test against a fake game server everywhere | Misses what breaks between the services: the web image's CSP and paths, rooms shared by two game servers, the validator's verdicts. A fake stays useful where Docker isn't (ADR 0120) |
| Run Linux on GitHub-hosted, as ADR 0005 said | The run builds three images before the first browser starts, past the break-even of ADR 0104 |
| Run the tests in Playwright's own container image | The stack already needs Docker on the runner, and the browsers would reach it through another network. `npx playwright install --with-deps` installs the same pinned browsers on the runner itself |
| Retries for flaky tests | A retry hides a race between the two players, the kind of bug these tests exist to find |
| Chromium only | WebKit is every browser on an iPhone, and its WebSocket and layout differ the most |

## Consequences

- **Good:**
  - a change that breaks the page, a flow between two players or the CSP fails its pull request, on all three engines;
  - the job is the first browser workload on the vendor's runners, and it holds nothing a vendor's machine could misuse.
- **Bad / risks:**
  - **the slowest check:** it builds three images and runs 24 tests (8 on each engine), and only short games keep it in minutes;
  - **an Incredibuild machine sees the code, the stack's random test password and the browsers' traffic** with that stack. All of it is public or thrown away with the runner;
  - **the browsers' system libraries come from apt on every run** (`--with-deps`), so an Ubuntu mirror outage fails the check;
  - **no retries means flakes are visible:** each one costs a rerun until it's fixed.
- **Follow-ups:**
  - Windows and macOS (ADR 0120);
  - measure the check's median on each fleet in the weekly re-measurement (ADR 0104), and move it if it falls under the break-even.

## How we'll know it was right

- The check's median total on Incredibuild stays under what it would take on GitHub-hosted Linux.
- Flaky failures stay rare: a test that fails without a code change gets an issue and a fix.
- A real UI or CSP regression fails this check before `main`.
