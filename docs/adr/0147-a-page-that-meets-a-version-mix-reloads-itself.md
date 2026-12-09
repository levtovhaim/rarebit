# 0147. A page that meets a version mix during a rollout reloads itself, and a missing asset's 404 is never stored

- **Status:** accepted; supersedes ADR 0028 in part (a missing asset's 404 sent without Cache-Control, and the rollout gap left to the chart)
- **Date:** 2026-12-10
- **Deciders:** platform owner

## Context

- **During a rollout of the web UI, old and new pods serve side by side** (2 replicas, a rolling update). Each request can go to either. A phone can get one version's `index.html` and then ask a pod of the other version for `assets/index-<hash>.js`. The result is a 404 and a blank page, until the player reloads, and nothing tells them to (#44, ADR 0028). A rollback has the same window.
- **Stickiness has been on the web target group since the shared chart** (`deploy/apps/web`: `lb_cookie`, an hour; the privacy page names its cookie). It keeps a page and its files on one pod, so most loads never meet the mix. Some still do:
  - the sticky pod leaves the target group in the middle of a load (it's the one being replaced);
  - the phone keeps no cookie;
  - kind and the previews run Traefik with no stickiness.
- **Some files are asked for long after the page loaded.** Fonts are fetched on first use; a lazily imported chunk would be too (the UI has none today). By then the pod that served the page may be gone, and no pod has that version's files.
- **The page can't save itself from inside its bundle.** If `index-<hash>.js` is the file that's missing, none of the page's code runs. The Content-Security-Policy (`script-src 'self'`, ADR 0029) allows no inline script and no inline event handler.

## Decision

- **Keep stickiness** on the web target group, as the first line.
- **A small guard runs first: `public/recover.js`.** It is a plain script, not built: Vite copies it as it is to the build's root, and it holds no text of its own. `index.html` loads it as the head's first script, before the page's own files.
  - **Its name never changes, and nginx serves it with `Cache-Control: no-cache`** under any prefix, like the page. So every version serves a copy, whichever pod answers.
  - **It listens for load errors in the capture phase,** before any element exists. Only the page's own hashed files count: a `<script>`, a `<link rel="stylesheet">` or a `<link rel="modulepreload">` under `assets/` on the page's origin, and Vite's `vite:preloadError` for a lazy import.
- **A failure while the page loads makes it reload itself:**
  - It shows a Hebrew notice in a banner ("המשחק מתעדכן לגרסה חדשה…", the game is being updated) and reloads after 1, 2, 4 and 8 s, then every 15 s.
  - It does this for at most 3 minutes from the first failure. Then it stops and shows "the page didn't load properly" with a reload button.
  - The run (its first failure and its count) is kept in `sessionStorage` for this tab, and ends with a load that succeeds. Without `sessionStorage` it can't count, so it never reloads by itself; it shows the button.
- **A failure after the page has loaded never reloads it.** The player may be halfway through an answer. The notice says a new version is there and offers the button.
- **A reload never loses the seat.** The seat is in `localStorage`, and the game resumes it by its token (ADRs 0020, 0122). No unload handler gives it up (ADR 0131's leave is a button).
- **The notice's text is the page's own.** `index.html` holds it as four hidden parts with `%LOCALE_RECOVER_*%` placeholders, which the build fills in from the locale (ADR 0136). The guard only shows and hides parts. The banner looks like the reconnecting banner (`.banner`).
- **A missing asset's 404 is sent with `Cache-Control: no-store`** (nginx's `@missing_asset`), so no cache keeps it and a reload asks the servers again. Before, the 404 was sent with no Cache-Control at all, which leaves a browser free to keep it on its own heuristics.
- **The browser tests play the mix by route interception** (`tests/e2e/specs/rollout.spec.ts`, on the fake and the stack):
  - the script is missing for one page load: the notice shows, the page reloads once by itself and plays;
  - a player's reload mid-game meets the mix: the reload recovers into the same seat;
  - a file is missing after the page has loaded: the notice offers the button, nothing reloads, and the button gets back into the same seat.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the previous release's assets in each new image (`COPY --from=<previous image>`) | The image build job has no registry credentials (ADR 0061: it builds and scans; only the push job takes the AWS role), so it can't pull the previous image. It also only fixes half the mix: an old pod still lacks the new files a new page names. |
| Stickiness alone | Already on, and not enough: it ends when the sticky pod leaves, it needs a cookie, and it exists only behind the ALB. |
| The guard inline in `index.html`, allowed by a CSP hash (`'sha256-…'`) | nginx's header would have to carry a hash computed at build time, and any change to the script changes the policy. A file the policy already allows is simpler. |
| The guard as a hashed asset, or in the bundle | A hashed name has the same problem it handles: a pod of the other version doesn't have it. In the bundle, it doesn't run when the bundle is the missing file. |
| A service worker that keeps the page's own files | It fixes the mix for repeat visitors only, and adds its own update cycle to a page whose updates are now one revalidation. |
| Reload with no limit, or exactly once | No limit can loop on a broken release. Once, behind a mix without stickiness, often lands on the wrong pod again: each retry wins only when the page and its files come from the same version. |

## Consequences

- **Good:**
  - no blank page: during a mix the player sees a notice, and the page comes back once a reload lands on one version, or offers a button after 3 minutes;
  - the same behaviour on the ALB, Traefik (kind, previews) and the local stack's nginx;
  - a missing file of an open page shows a notice instead of a silent failure, and a lazily imported chunk added later is covered.
- **Bad / risks:**
  - **Every page load revalidates one more small file** (a 304 while it's unchanged; 6 KB, 2.5 KB gzipped, after a release that changed it).
  - **The release that adds the guard isn't covered by it.** During that one rollout, old pods answer 404 for `recover.js`, which the page ignores, and old pages don't load it.
  - **A broken release (a page naming files no pod has) now reloads for 3 minutes** before it shows the button, instead of staying blank. Its access log shows the same client asking for the page about 16 times.
  - **A failed font isn't seen:** browsers report no element error for it, and it falls back to the system font for that page load.
  - **The script is plain JavaScript outside the bundle.** `tsc` checks it (`// @ts-check`, `allowJs`), and its unit tests run the file itself in a sandbox (`apps/web/test/recover.test.ts`).
  - `sessionStorage` holds the run's count for the tab; the privacy page says so.

## How we'll know it was right

No blank-page reports during rollouts. In the web server's access log during a rollout: a 404 for `assets/index-*.js`, then the same client's next page load within seconds, never a run of 16. In the browser tests, `rollout.spec.ts` stays green on every engine.
