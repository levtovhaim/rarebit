# 0138. A unit-test coverage floor per app

- **Status:** accepted
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **Nothing measured coverage.** `make game`, `make bots`, `make web` and `make validator` ran the unit tests and passed when they passed. A change that added untested code, or deleted tests, was as green as one with tests (#303).
- **Many contributors, human and agent, change the apps in parallel.** A reviewer can't tell from a diff whether the code it adds is tested; a number per app can.
- **Today's coverage, measured on 2026-12-08 on `main` at `b894033`** with the unit tests each `make` target runs (no Redis, Postgres or browser). Bots and the validator were measured at `2b041c6`; neither changed between the two commits.

  | App | Measure | Measured | Floor |
  |---|---|---|---|
  | game | vitest v8, lines of `src/**` | 64.71% | 64 |
  | web | vitest v8, lines of `src/**` | 68.87% | 68 |
  | validator | `go test -cover`, statements | 63.0% | 62 |
  | bots | vitest v8, lines of `src/**` | 25.22% | 24 |
- **The integration suites aren't counted.** They need a service (Redis, Postgres, Docker), run in their own `make *-integration` targets, and cover what the unit tests can't reach: most of `apps/bots`, the game's Redis code, the validator's store. Counting them would tie the number to Docker on the machine.

## Decision

**Each app's unit tests keep their coverage at or above a floor, written in `ci/coverage-floors.json`, and the app's `make` target fails below it.**

- **What's measured:** for game, bots and web, the line coverage of every file under `src/` (untested files count as 0), from vitest with `@vitest/coverage-v8` (the `make` target runs the unit tests from an empty `coverage/` and reads `coverage/coverage-summary.json`); for the validator, the statement coverage of `go test -race -coverprofile` over every package.
- **The check:** `ci/coverage-floor.sh <app> <percent>`, called by `make game`, `make bots`, `make web` and `make validator` after the tests. Below the floor it fails (exit 1) and names both numbers. A value that isn't a percent, an empty one included, fails too (exit 2): a coverage report that went missing never passes.
- **The floors start a little below today:** today's number minus half a point, rounded down to a whole percent, so no check goes red the day the floor lands, and a change that only moves the number by noise passes.
- **The floor ratchets by hand:** when a run ends 2 points or more above the floor, the check says so, and the pull request raises the floor. A floor goes down only in a pull request that changes `ci/coverage-floors.json` and says why.
- **What's measured is set in the Makefile, not in the app:** the vitest flags (`VITEST_COVERAGE`) and the Go test command are in the root `Makefile`, and `ci/test-coverage-floor.sh` refuses a `coverage` setting in an app's vite or vitest config and a coverage-ignore hint (`v8`, `c8` or `istanbul ignore`) in its `src/`. An app's `npm test` runs its tests without coverage.
- **The floors are in `ci/`,** which has a code owner (`.github/CODEOWNERS`), and a change under `ci/` runs every check (`ci/checks.yaml`); the `Makefile` has a code owner too. Approval isn't enforced yet ([CLAUDE.md → Review](../../CLAUDE.md#review)), and the tests run in the same checkout before the check, so test code could still rewrite the report or the floors. Until approval is enforced, the floor catches coverage that drops by accident, not a change written to get past it: that's review's job.
- **vitest and its coverage plugin move together:** `@vitest/coverage-v8` needs vitest's exact version. Renovate already groups their minor and patch updates per app; a rule in `renovate.json` groups their majors too.

## Alternatives considered

| Option | Why not |
|---|---|
| vitest's own `coverage.thresholds`, in each app | The floor would live in the app's files, which a pull request to that app changes without the CI owner's review; and the validator would still need its own check |
| A coverage service (Codecov, Coveralls) with a pull request comment | A third party with the repository's token and every commit's coverage, for a number one script can check |
| Fail when coverage drops at all (compare with `main`) | Needs `main`'s report in every run, and fails on noise: a refactor that deletes a tested line lowers the percent |
| Count the integration suites too | Ties the number to Docker on the machine; a skipped suite would lower it silently |
| Branch or function coverage too | More numbers to keep; lines and statements are the ones each tool reports for both languages |

## Consequences

- **Good:** untested code now shows up as a number in each app's check, and a pull request that lowers a floor is visible in review.
- **Bad / risks:**
  - a floor rewards any test that runs code, shallow or not: it's a floor, not a measure of good tests;
  - bots' floor is low (most of it is tested by its integration suite only), so it guards little there;
  - coverage adds instrumentation to the unit tests `make` runs; the ones with timing assertions run a little slower (the test step's duration in CI shows it);
  - the floor stops accidents, not someone set on getting past it, until code-owner approval is enforced;
  - the floors only rise when someone raises them.
- **Follow-ups:** none.

## How we'll know it was right

A floor that fails on pull requests that only moved noise, or never fails in months, would mean its margin is wrong; one raised by hand every few weeks means it works.
