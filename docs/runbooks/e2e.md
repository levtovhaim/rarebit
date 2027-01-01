# Runbook: the browser tests fail (the `e2e` and `e2e-fake` checks)

- **Alert(s):** none; a failed `e2e` or `e2e-fake` check on a pull request (`.github/workflows/ci.yml`), and so a failed `ci-ok`; on `main`, the issue `ci: a check failed on main` (ADR 0132).
- **Service:** the browser tests, [`tests/e2e`](../../tests/e2e) (ADR 0119), against the local stack ([`compose/`](../../compose)), and against the fake game ([`tests/fake-game`](../../tests/fake-game), ADR 0120) on Linux, Windows and macOS
- **Severity:** ticket (the pull request waits; running environments aren't touched)
- **Last fired on purpose:** 2026-12-03, locally, each restored after: the page served with `dir="ltr"` (the right-to-left test failed on every engine); an inline style the CSP blocks (every test failed on the page check); the stack's password planted in a file, in a trace's zip and in a zip embedded in the HTML report (each time the scan removed both folders, naming the file, never the value). 2026-12-08, `specs/a11y.spec.ts` on Chromium against the fake, each restored after: the nickname field without its label and placeholder (`label (critical)` at `#nickname` on the home screen); `--graphite-soft` at `#a0a4ad` (`color-contrast (serious)`, 2.43:1, nine elements on the home screen; six with the gradients left on); no `useScreenFocus` (`the lobby's heading takes focus`, focus on `body`).

The suite plays the web UI the way two players do: two browser contexts on a phone's screen, in Chromium, Firefox and WebKit, against the stack `make up` starts. Every test also fails on a Content-Security-Policy violation or an uncaught error on the page, and `specs/a11y.spec.ts` plays a whole game checking every screen with axe-core's WCAG 2 A and AA rules and where focus goes on each screen change (ADR 0126, [below](#an-axe-failure)). Tests tagged `@stack` need the real validator; `E2E_TARGET=fake` skips them.

## Run it locally

```sh
RAREBIT_ROUND_SECONDS=5 RAREBIT_MAX_ROUNDS=2 make up e2e   # the stack with short games, then the suite
make down                                                  # removes the stack and its volumes
```

`make e2e` installs the suite's pinned packages, type-checks it, downloads Playwright's builds of the three browsers (their versions come with `@playwright/test`'s pin) and runs every test. The HTML report goes to `tests/e2e/playwright-report/`, and a failed test's trace and screenshot to `tests/e2e/test-results/`; both are git-ignored.

- **Once per workstation,** the browsers' system libraries: `cd tests/e2e && sudo npx playwright install-deps`. CI installs them on every run (`--with-deps`).
- **On Windows,** the stack runs in WSL and WSL forwards its port, so the suite can also run from Windows: in `tests/e2e`, `npm ci --ignore-scripts`, `npx playwright install chromium firefox webkit`, then `npx playwright test`. The packages have no native code, so one install serves both sides.
- **Without short games** the stack's defaults (15 s rounds, 3 rounds, `compose/README.md`) make the suite several times slower: start it with the two variables above (`make down` first if it's already up).
- **One browser, one test, or watch it:**

  ```sh
  cd tests/e2e
  npx playwright test --project=webkit           # chromium, firefox or webkit
  npx playwright test -g "reload"                # tests whose title matches
  npx playwright test --headed                   # see the browsers
  npx playwright test --ui                       # step through, with the DOM at each step
  npx playwright show-report                     # the last run's report
  ```

- **Another target:** `E2E_BASE_URL=<url> npx playwright test` (default `http://127.0.0.1:8080`). For a target without the real validator, add `E2E_TARGET=fake`.

## What it means

| Symptom in the job log | Cause | Fix |
|---|---|---|
| `make up` fails: `container … is unhealthy` or `--wait` timed out | a service of the stack didn't start; the line before names it | run `make up` locally and read that service's log (`docker compose -f compose/compose.yaml logs <service>`); its own runbook ([web](web.md), [game](game.md), [validator](validator.md)) |
| `e2e: no web UI at …` | nothing serves the page at `E2E_BASE_URL`, or not the web UI | start the stack (`make up`), or fix the URL |
| `e2e: E2E_BASE_URL must be http(s)://host[:port]` | the URL has a path, a query or other characters; the suite plays from the site's root | give the host and port only |
| `Host system is missing dependencies to run browsers` | the browsers' system libraries aren't installed | `sudo npx playwright install-deps` once (CI does it on every run) |
| `Executable doesn't exist at …ms-playwright…` | the browsers of this Playwright version aren't downloaded | `npx playwright install chromium firefox webkit` (`make e2e` does it) |
| `browserType.launch: spawn UNKNOWN` for Firefox on Windows, and Windows' Application log says `Dependent Assembly mozglue … could not be found` | seen on Windows 10 22H2 with Playwright's Firefox 159 build: Windows won't start it, though `mozglue.dll` is there; cause not found | run Chromium and WebKit there (`--project=chromium --project=webkit`) and Firefox on Linux: WSL or CI |
| `apt` or download errors in `playwright install --with-deps` | an Ubuntu mirror or the browsers' CDN failed | rerun the job (`gh run rerun <run-id> --failed`) |
| a test times out waiting for `סיבוב 1 מתוך` or `תוצאות סיבוב` | the game didn't start or a round didn't end: a game server is down, or the rounds are long (the stack started without the short-game variables) | the trace shows the last screen; [game runbook](game.md) |
| `no CSP violation and no uncaught error on the page` | the page broke its own CSP (the message names the directive and what was blocked), or a script threw | fix the page or the policy (ADR 0029, [web runbook](web.md)); an uncaught error is a bug in `apps/web` |
| `axe: WCAG 2 A and AA violations on the <screen> screen` | the page broke an accessibility rule on that screen: the message lists each rule, its help page and the elements | [An axe failure](#an-axe-failure) below |
| `screens that changed while axe ran, in every round` | a round, the vote or the results ended while axe was still checking it, in both rounds: a slow or overloaded machine | rerun once; if it repeats, see [An axe failure](#an-axe-failure) → slow machine |
| `the lobby's heading takes focus` (or the round's field, the vote's, the results', the final ranking's) | a new screen no longer moves focus to its heading, or a round to its answer field (`apps/web/src/screen.ts`) | [An axe failure](#an-axe-failure) → focus |
| an answer the test sent shows `✗` | the word left its category, or the validator's matching changed | the test takes its words from `data/categories` (`support/words.ts`); compare with `rarebit-cli check` |
| only WebKit (or only Firefox) fails | an engine difference, the reason the suite runs three | `--project=webkit` locally, with the trace |
| `webkit: a page load started again: no response to / in 10 s` in the job log, and the test passed | WebKit on Windows sometimes sends a new context's first request and gets no answer and no error. `openHome` (`loadPage` in `support/game.ts`) gives a WebKit page load 10 s for its first response, then loads the page once more on the same page, which keeps the test's init scripts, clock and listeners. The new load cancels the stuck request and goes out on a new connection | nothing for one run. If the line shows in most Windows runs, open an issue with the counts: `gh run view <run-id> --log \| grep -c "page load started again"` |
| a `[webkit]` test fails in `page.goto` with `Timeout 10000ms exceeded`, `waiting until "commit"`, after that line; or times out in `page.goto`, `waiting until "load"`, the screenshot blank and the trace's only request, the page itself, without a response | the same stall, twice in a row on one page; or a page loaded without `openHome`, which has no second try. It was first seen with a new WebKit network process for each test (#275). The suite keeps one idle context in each worker's WebKit (`networkProcessKeeper`), so one network process serves every test, but the stall came back with that process alive and serving the test's other page (runs 48053651883 and 48055934835, 2026-12-08). The cause is still unknown: the fake logs no requests, so a trace can't say whether the request reached it | check that the spec imports `test` from `../support/game` and loads its pages through `openHome`. Then rerun once, and open an issue with the trace if it repeats |
| a `[webkit]` test on Windows times out in `click`, `waiting for element to be visible, enabled and stable`, on a button the trace shows | both of WebKit's pages stopped drawing in the same second, so the button never counted as stable. Seen once, in one of the first 24 runs on GitHub's Windows runner (`rematch.spec.ts`, run 51091137903, 2026-12-22). The cause is unknown | rerun once. If it shows again, open an issue with the trace |
| a locator matches nothing: `getByRole(…)` or `getByText(…)` | a label or text in the UI changed | if the change was meant, update the test in the same pull request |
| `scan-artifacts: a secret from compose/.env is in …`, then `removed the report and traces` | one of the stack's Postgres passwords was in the report or a trace, or a zip in them couldn't be read (the line says which) | see "The artifact" below; the check fails on purpose |
| `scan-artifacts: the scan failed (…), so it counts as a find` | the scan itself broke; it removed the report and traces rather than let them go out unchecked | rerun; if it repeats, run `python3 tests/e2e/scan-artifacts.py compose/.env tests/e2e/playwright-report tests/e2e/test-results` locally on a failed run's output |

## Impact on players

None directly: nothing is deployed. A failure means the pull request would ship a page, a flow or a policy that doesn't work in a phone's browser.

## Diagnose (first 5 minutes)

1. The job log's list of tests: which test, which browser (`[chromium]`, `[firefox]`, `[webkit]`) and the first error line.
2. The artifact (below): the report's failed test, its screenshot and its trace.
3. If it's the stack, not a test: run it locally (`make up`) and read the services' logs. CI keeps no stack logs.

### The artifact

A failed run uploads `e2e-linux` (7 days): the HTML report and the traces. A passing run uploads nothing.

```sh
gh run download <run-id> -n e2e-linux -D e2e-artifact
cd tests/e2e
npx playwright show-report ../../e2e-artifact/playwright-report
npx playwright show-trace ../../e2e-artifact/test-results/<test folder>/trace.zip
```

The trace has every action, the page's DOM before and after it, the console, and the network, WebSocket frames included. Each player has its own trace. Open traces with `show-trace` on your machine; they hold the page's traffic with the test stack.

Before the upload, `make e2e` checks the report and the traces, archives inside them included, for the stack's own secrets: the random Postgres passwords in `compose/.env` (every value in it). If it's there, it deletes both folders and fails the check, and the log names the file, never the value. It fails closed: a zip it can't read or that is nested too deep, or an error of the scan itself, removes them too. The page never sees those passwords, so a hit is a bug: find what put it in the page or a test (a log line, an error message) and fix that.

## Fix

- **A real failure:** fix the code, or update the test when the change was meant (a new label, a new step), in the same pull request.
- **A flaky test** fails, then passes on a rerun with no change. The suite has no retries on purpose (ADR 0119): a retry would hide a race between two players.
  1. Rerun once to unblock the pull request: `gh run rerun <run-id> --failed`.
  2. Reproduce it locally, with the short-game stack up: `npx playwright test -g "<title>" --project=<browser> --repeat-each 20`. A race that shows only on a slow runner often shows here with more workers than cores (`--workers=8`).
  3. Read a failing trace. The usual causes: waiting a fixed time instead of for a state, a locator that matches the screen being replaced, two players acting before both see the same phase, or a value read in two steps while the screen changes. A locator's `evaluate` finds its element in one round trip and reads it in another: the round's timer changes its squares every second, so a read of the first urgent square could land on one crossed out in between (#360). And the page is in use before its `load` event, which waits for its fonts too: a value the page sets in that event (`recover.js` ends its run there) is read after `page.waitForLoadState("load")`, not after a button turns enabled. To check a page before it reloads itself, hold its clock (`page.clock.pauseAt`), not the reload's request: Playwright waits for a pending navigation before it looks for an element (#424).
  4. Fix it with a state to wait for, never a sleep: a web-first assertion such as `toBeVisible` or `toHaveText`, or, for several computed values that must come from the same moment, one `page.waitForFunction` that checks the state and reads them all in the same pass (`specs/motion.spec.ts`).
  5. If it can't be fixed the same day: open an issue with the traces and mark the test `test.fixme(…)` with the issue's link, in a pull request of its own (CLAUDE.md, rule 9). The fix removes it.

## Verify

`make e2e` passes locally (every test on all three browsers), and the `e2e` check passes on the pull request.

## An axe failure

`specs/a11y.spec.ts` (ADR 0126) plays a game as two players and, on the host's page, runs axe-core (`support/axe.ts`) on the home page, the lobby, a round, the room vote, the results and the final ranking, with the rules tagged `wcag2a`, `wcag2aa`, `wcag21a`, `wcag21aa` and `wcag22aa`. Any violation fails the test. `page.spec.ts` and `accessibility.spec.ts` run it on the privacy page and on the accessibility statement. The second also proves what the statement claims beyond axe (ADR 0197): its "the focus shows on: …" failure lists the controls Tab stopped at, and the last one has no ring, or sits under something or off the screen; "Tab never reached the element" lists them too, and if they're only text fields, that browser's Tab skips buttons (WebKit on a Mac does, so the test presses Option+Tab there); its lists of parts "px in" or "to" are what sticks out of the screen at a 400% zoom, with where each starts and ends.

**Reading it.** The error names the screen, then one entry per rule:

```
Error: axe: WCAG 2 A and AA violations on the home screen
…
+ Array [
+   "label (critical): Form elements must have labels
+   https://dequeuniversity.com/rules/axe/4.14/label?application=playwright
+   at #nickname: Fix any of the following: Element does not have an implicit (wrapped) <label> Element does not have an explicit <label> …",
+ ]
```

The rule id (`label`), its impact, what it asks, its help page (what the rule checks, how to fix it, which WCAG criterion), and each element as a CSS selector with axe's own reason. The trace shows the page at that moment.

**Reproduce it:** the spec alone, against the stack or the fake: `npx playwright test specs/a11y.spec.ts --project=chromium` in `tests/e2e` (add `E2E_TARGET=fake E2E_BASE_URL=http://127.0.0.1:8081` for the fake). Firefox and WebKit compute some things differently (contrast with their own font rendering, accessible names): try the project that failed.

**Fix it in `apps/web`,** never by excluding the element:

| Rule | Usual cause here | Fix |
|---|---|---|
| `color-contrast` | a color from the palette on the paper, or a new one, under 4.5:1 (3:1 for large text) | darken it in `src/styles.css`; the palette's ratios are in ADR 0126 |
| `label`, `button-name`, `svg-img-alt` | a field, a button or an image with no name a screen reader can say | a `<label htmlFor>`, the button's own text, or `aria-label` (Hebrew, in the locale: `src/locales/he.ts`) |
| `aria-prohibited-attr` | `aria-label` on a plain `<span>` or `<div>`, which screen readers ignore | give it the role it is (`role="img"` for marks such as ✗), or put the words in the text |
| `aria-valid-attr-value`, `duplicate-id-aria` | an `aria-describedby` or `htmlFor` that points at a missing or repeated id | one id per element, rendered whenever something points at it |
| `target-size` | a control smaller than 24 × 24 px (the design's own rule is 44 px) | the button's padding or size |

**What it doesn't fail on.** axe's "incomplete" findings (it can't decide: a single letter, a cell of ✗ marks, a name the sticky buttons cover) are in the HTML report as annotations, `axe: to review by hand on the <screen> screen`: look at them when the report shows new ones. The check turns off the page's decorative gradients for the run (the grid, the fade, the highlighter), so contrast is measured against the paper; text over the grid lines themselves isn't measured.

**Exclusions.** None today. If a violation can't be fixed in the pull request that found it, exclude that one selector in the spec (`checkA11y(page, screen, marker, ["<selector>"])`) with a comment naming the issue that fixes it, never a whole rule.

**Slow machine.** A round and the results last 5 seconds in the short games. The vote lasts up to 15: the spec votes once axe has checked its screen, and that ends it (ADR 0193). If axe is still running when the screen changes, the spec checks that screen again in the next round (the report says `axe: the screen changed while axe ran`), and fails only if it changed in every round. One axe run takes about 250 ms in WebKit on a 4-core Windows workstation; if a runner takes seconds, look at its load (`peak memory in use` in the e2e-fake log) before the test. A loaded machine misses the round itself too: on an 8-thread Windows workstation busy with other work, WebKit with four workers (`--repeat-each 3`) failed in `answer()` (`✓ נקלטה` not shown before the round ended) in 3 of 3 runs of this spec and 2 of 3 of `game.spec.ts`; with `--workers=1`, 6 of 6 passed. GitHub's Windows runner needs two settings of its own, both for the first tests after Firefox starts ([the measurements](../benchmarks/moved-checks.md#why-the-browser-tests-stalled-on-githubs-windows-runner)):

- **8-second rounds** (`E2E_ROUND_SECONDS` in `_e2e-fake.yml`, 5 elsewhere). Its first steps take up to a second each, so reading a round and typing took 4.7 of 5 seconds, and the click then waited on the next round's empty field until the test's two minutes were up (run 51066792071). No test checks the length itself.
- **Temporary files on the job's disk** (`tests/fake-game/run-e2e.sh`). `%TEMP%` is on `C:`, the system's disk, and a new Firefox writes about 95 MB of profile there. When Windows keeps `C:` busy in the same seconds, every step waits for the disk while the processor is idle: in run 51078855508 the pages stood still for about 25 seconds. So the profiles go to `D:`, where the job's folder is. Firefox still loads system files from `C:`, so a stall is rarer now, not impossible: rerun once, and if it repeats, open an issue with the trace.

Every step slow at once in a trace, with the processor idle, is this kind of stall. Look at the disks (`typeperf` on Windows), not only at the processor and memory.

**Focus.** The same spec checks that each new screen's heading has focus, and a round's answer field. A failure there means `useScreenFocus` (`apps/web/src/screen.ts`) no longer runs on that screen change, a screen lost its `<h1>`, or another element took focus first. The unit tests in `apps/web/test/screen.test.ts` cover the decision; the trace shows which element had focus.

## The `e2e-fake` check: the same tests against the fake game

The same suite plays [`tests/fake-game`](../../tests/fake-game) (ADR 0120): one Node process that serves the built web UI and the game's protocol from memory, where the stack's Linux containers can't run. Tests tagged `@stack` are skipped. [`tests/fake-game/run-e2e.sh`](../../tests/fake-game/run-e2e.sh) does the whole run on every OS: it builds the web UI, starts the fake on 127.0.0.1:8081 with two 5-second rounds (8 seconds on Windows in CI), plays the suite with `E2E_TARGET=fake`, and stops the fake.

- **Where it runs:** Linux and Windows on every pull request that touches `tests/e2e/`, `tests/fake-game/`, `apps/web/` or `data/categories/`, and on every push to `main`; macOS twice a week and by hand, in the `macos` workflow (ADR 0191). All on GitHub-hosted runners (`ci/runner-policy.yaml`, class `e2e`).
- **Locally, no Docker needed:** `make e2e-fake`; on Windows, in Git Bash, `bash tests/fake-game/run-e2e.sh`. `E2E_PROJECTS="chromium webkit"` picks the browsers, `E2E_FAKE_PORT` the port. On Linux, the browsers' system libraries once: `sudo npx playwright install-deps` in `tests/e2e`.
- **The fake alone:** `node tests/fake-game/server.mjs --port 8081 --web apps/web/dist --round-seconds 5 --rounds 2` (after `make web`), then `E2E_TARGET=fake E2E_BASE_URL=http://127.0.0.1:8081 npx playwright test` in `tests/e2e`. Its options and what it doesn't cover: [`tests/fake-game/README.md`](../../tests/fake-game/README.md).

| Symptom | Cause | Fix |
|---|---|---|
| on Linux, `e2e` passes and `e2e-fake` fails on the same test (or the reverse) | the fake no longer plays like the game: a new test or UI step relies on something the fake doesn't do | make the fake do it (`tests/fake-game/lib/`), with a unit test, in the same pull request; if only the real stack can do it (the validator's matching, the word filter, Redis), tag the test `@stack` |
| `e2e-fake: the fake didn't answer on 127.0.0.1:8081/readyz`, with the fake's log | the fake didn't start: the port is taken, or `apps/web/dist` or the word lists are missing | the log's last line says why; locally, stop what holds the port or pick another with `E2E_FAKE_PORT` |
| fails on Windows only | an engine's Windows build differs, or the machine is slow: a trace whose steps take half a second or more each ("Slow machine" above) | the job's log prints the machine and `peak memory in use`; the artifact `e2e-fake-windows` has the traces; run `bash tests/fake-game/run-e2e.sh` from Git Bash on a Windows machine |
| on Windows, an answer never shows locked in (`.locked-answer`, `✓ נקלטה`), and the trace shows `החיבור נפל. מתחברים מחדש…` right after the click on `שליחה`, then a second WebSocket | the machine's clock jumped forward. The Windows machines CI used until 2026-12-22 started 13–15 s slow and jumped to the right time about 30 s into the job ([finding 6](../benchmarks/ci-runner-lifecycle.md#the-machine)): in 31 of 32 Windows jobs measured from 2026-12-03, in none of 33 Linux jobs. GitHub's start synchronized. A browser that takes up the new time at once (Firefox) finds the connection's ping overdue when it sends, so socket.io-client holds the answer back and closes the connection. Before the fix for #287 the page resent it only when its 6 s wait for a reply ran out, after the 5-second round | the page now fails a send the moment its connection drops and resends it as soon as the next one is back (`apps/web/src/connection.ts`); `specs/clock-jump.spec.ts` plays the jump in each browser. If it shows again, that resend broke: run that spec |
| on Windows, an answer in a round shows `הזמן נגמר: התשובה לא נקלטה.` as soon as it's sent, while the timer still shows seconds left, and nothing reconnects | the same jump, reaching the fake late: Node on Windows takes up a forward change of the system clock when it next resyncs its own, up to a minute later. On `Date.now()` the fake's clock then jumped mid-suite, and a round running at that moment had its deadline in the fake's past, so every answer was refused as too late (pull request #280, run 47655169100; run 48237566951, where the trace shows the browser's clock stepping 14.6 s two seconds later) | the fake's clock no longer follows the machine's: `steadyNow` in `tests/fake-game/lib/game.mjs` is the wall time it started at moved on by a monotonic timer, and its test `the default clock: …` plays the step (`cd tests/fake-game && npm test`). If it shows again, something in the fake reads `Date.now()` for a deadline again |
| `browserType.launch: spawn UNKNOWN` for Firefox on a Windows workstation | Windows won't start Playwright's Firefox build there (above) | the check's Windows runner is where Windows Firefox is tested; run Chromium and WebKit locally |
| `Install Node (Windows)` fails | `setup-node` couldn't download the `.mise.toml` pin | rerun the job; if the version can't be found, check the pin in `.mise.toml` |
| `Read the Node pin (Windows)`: `no single node pin in .mise.toml` | the `node = "x.y.z"` line changed shape | keep the pin on one line as `node = "x.y.z"` |
| the issue `ci: a check failed on main` names an `e2e-fake` job | a leg failed on `main`, or in the `macos` workflow (a job GitHub dropped isn't counted: the comment lists it apart) | read the leg's artifact (`e2e-fake-macos`, `e2e-fake-windows`, …) and fix it in a pull request; `docs/runbooks/ci-checks.md` → On main |
| a job waits minutes for a runner | many jobs at once share GitHub's limit of 20, or its pool is short | [ci-runner-fallback.md](ci-runner-fallback.md#what-it-means) |

A failed run uploads `e2e-fake-linux`, `e2e-fake-windows` or `e2e-fake-macos` (7 days): the HTML report and the traces, as in "The artifact" above. The fake holds no secret, so they aren't scanned.

## Roll back or escalate

Nothing to roll back: the check runs no environment. A failure that blocks many pull requests and isn't in the code (the runner, the mirrors, the browsers' downloads) goes to [ci-checks.md](ci-checks.md) or, for the runner, [ci-runner-fallback.md](ci-runner-fallback.md).

## Prevention

- Each new screen or flow gets its test in the same pull request.
- A flaky test gets its issue the first time, not the third.
