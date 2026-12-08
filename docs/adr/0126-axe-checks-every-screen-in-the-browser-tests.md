# 0126. axe-core checks every screen of a game in the browser tests, against WCAG 2 A and AA

- **Status:** accepted; adds to ADR 0119 (what the browser tests check) and ADR 0120 (the same on the fake game)
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **Nothing checked accessibility.** The browser tests (ADR 0119, ADR 0120) fail on a Content-Security-Policy violation or an uncaught error, and assert labels and roles where a test needs them. The design rules (contrast of at least 4.5:1, results never by color alone, tap targets of 44 px) were written down and checked by eye, once. An outside review (#297) said screen changes, the round results among them, reached a screen reader silently, and that contrast and labels weren't checked.
- **What the review found was partly there already:** the timer speaks once at 5 seconds, errors are `role="alert"`, the connection state, the answer taken, the suggestion and the rematch hint are live regions. What was missing: a screen change said nothing (fixed in the web UI in the same change, `apps/web/src/screen.ts`), and no automated check existed.
- **The players are on phones, in three engines** (ADR 0119), and the game moves between screens by itself: a round, the vote and the results last 5 seconds each in the tests' short games.
- **The page is a squared notebook:** the paper's grid is a CSS gradient on the body, and so are the round letter's box, the fade above the buttons and the highlighter under the player's own name. A contrast checker can't compute a ratio over a gradient.

## Decision

**axe-core, through `@axe-core/playwright`, runs inside the existing Playwright suite on every screen a game reaches, with the WCAG 2.0, 2.1 and 2.2 rules at levels A and AA, and any violation fails the test.**

- **Where:** `tests/e2e/specs/a11y.spec.ts`, with the check in `tests/e2e/support/axe.ts`. Two players play a whole game, and the host's page is checked on the home page, the lobby (both players in), a round (with an answer locked in), the room vote (the guest's answer is no word, so the room votes), the results and the final ranking. It runs wherever the suite runs: the whole stack on Linux and the fake game on Linux, Windows and macOS, in Chromium, Firefox and WebKit. No new job, no new check.
- **The rules:** axe's tags `wcag2a`, `wcag2aa`, `wcag21a`, `wcag21aa` and `wcag22aa`, about 70 rules. Best-practice rules outside WCAG aren't run.
- **A failure says what to fix:** one entry per rule, with its id and impact, what it asks, its help page, and each element it found as a selector with axe's summary of why ([runbook](../runbooks/e2e.md#an-axe-failure)).
- **Contrast is measured against the paper:** for the run, the check turns off every gradient background through the CSSOM (which the page's CSP allows), and turns them back on after. Otherwise axe reports every text on the notebook as "incomplete", and contrast would go unchecked on most of the page.
- **"Incomplete" doesn't fail:** what axe can only partly decide (a single letter, a cell of ✗ marks, a name the sticky buttons cover in a long list) goes into the test report as an annotation for a person to look at.
- **Legacy mode:** one `axe.run` in the page, instead of a run per frame finished in a new blank page. The page has no frames, it's about three times faster in WebKit (about 250 ms against 750 ms), and it opens no page in the player's browser context.
- **A screen that changes while axe runs** (the round ended mid-run on a slow machine) is checked again in the next round; the test fails if a screen couldn't be checked in any round. Violations fail the test either way.
- **Exclusions:** none. If one is ever needed, it's a single selector, with a comment naming the issue that fixes it. Rules are never disabled.
- **The same spec checks focus on each screen change:** the new screen's heading has focus (the round's answer field on a round), and the results' heading carries the player's own line as its description. axe can't see behaviour; these assertions do.
- **Pinned:** `@axe-core/playwright` 4.14.1 (published 2026-11-24) and its `axe-core` 4.14.1 (2026-11-16), exact in `tests/e2e/package-lock.json`. MPL-2.0, a test tool only: nothing ships it.

## Alternatives considered

| Option | Why not |
|---|---|
| Lighthouse's accessibility audit | Chromium only, a page load at a URL: it can't reach a round, a vote or the results, which only exist inside a game between two players. Its accessibility audit is axe's rules underneath |
| pa11y, or axe's CLI | A runner of its own that loads a URL, with the same limit: no game to play |
| `eslint-plugin-jsx-a11y` | Reads the source, not the page: no contrast, no computed names, nothing about what renders in which state. Useful beside axe, not instead of it; there's no ESLint in the repo today |
| Manual screen-reader testing only | Not repeatable on every pull request. Still needed (below), since axe finds only part of what fails WCAG |
| axe's default mode (a run per frame, finished in a blank page) | Three times slower in WebKit, where a 5-second screen sometimes changed before the run ended; and a page opened in the player's context during the test |
| Fail on "incomplete" too | Undecidable cases (a one-letter text, a name the sticky bar covers) differ from one engine and run to another: the check would flake |
| Leave the gradients on | Text straight on the notebook comes back "incomplete": contrast is checked only where an element has a solid background of its own (buttons, fields, the home page's example card). In a control with the soft graphite turned light grey, axe flagged nine elements on the home page with the gradients off and six with them on: the tagline, the "RAREBIT" line and the divider above the room code went unchecked |

## Consequences

- **Good:**
  - a missing label, a name-less button, an ARIA attribute where it does nothing, or text below 4.5:1 on the paper fails its pull request, on all three engines, with the rule and the element in the message;
  - its first run found one: the strikes in the standings, `<span aria-label="1 פסילה">✗</span>`, a label screen readers ignore on a plain span (axe: `aria-prohibited-attr`), fixed with `role="img"`.
- **Bad / risks:**
  - **axe finds only part of WCAG:** it doesn't hear what a screen reader says, judge whether a label makes sense, or follow focus. The focus assertions cover screen changes; the rest needs people;
  - **contrast over the gradients themselves isn't measured:** text that crosses a 1 px grid line, or sits on the highlighter. Worked out by hand from the palette: the red pen `#C8102E` is 5.73:1 on the paper and 3.99:1 on a grid line `#C7D6EC`; graphite-soft `#565B66` 6.63:1 and 4.62:1; ink `#2340B8` 8.19:1 and 5.71:1;
  - **the check changes the page for the run** (the gradients off), so a contrast problem that only the gradients cause wouldn't show;
  - **about 40 s per browser** (a whole game of two 5-second rounds) on each e2e run;
  - **only the host's screens are checked**, in a private room: the quick-play lobby, the guest's vote screen (its own answer voted on), the reconnecting banner and the lost-room screen aren't reached.
- **Follow-ups:** a pass with a screen reader on a phone (VoiceOver on iOS, TalkBack on Android) over a whole game; the quick-play lobby and the reconnecting banner in the spec.

## How we'll know it was right

Pull requests fail on real violations and their messages are enough to fix them without running axe by hand; and a manual screen-reader pass finds nothing axe should have caught. If the check flakes (a screen that changes under it in every round, or engines that disagree), revisit the timing first, then the scope.
