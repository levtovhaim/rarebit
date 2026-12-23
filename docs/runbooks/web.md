# Runbook: the web UI doesn't load, doesn't connect, or loads wrong

- **Alert(s):** none yet; with the monitoring stack, the game's alerts and the synthetic game cover what players feel.
- **Service:** [`catalog/web.yaml`](../../catalog/web.yaml)
- **Severity:** page (nobody can play)
- **Last fired on purpose:** 2026-11-25, `make web-image-smoke` and its negative controls: an image without `add_header_inherit merge` (the page lost its CSP), one with fonts inlined as `data:` URLs (blocked by the CSP), and a stop by SIGTERM instead of the image's SIGQUIT (the download in flight was cut off). 2026-12-10, `tests/e2e/specs/rollout.spec.ts` against the fake game with a build whose page lacks `recover.js`: the page stayed blank on Chromium and WebKit; with the guard it reloaded, and the player mid-game got the seat back.

## What it means

The UI is static files served by nginx from the web image ([apps/web](../../apps/web/README.md), ADRs 0027–0029). It fails in one of three places:
- **it doesn't load:** a blank page, or the HTML loads without its scripts and styles;
- **it loads but doesn't connect:** the home screen stays on "מתחברים…" (connecting), or a joined player sees the reconnecting banner and never gets back;
- **it loads wrong:** an old version after a deploy, or fonts that look different (a blocked font falls back silently).

## Diagnose (first 5 minutes)

1. Is the pod serving? `kubectl get pods -l app.kubernetes.io/name=web`, then from inside the cluster `curl -s http://<pod-ip>:8080/version` and `curl -s http://<pod-ip>:9113/metrics` (the metrics port; no Ingress routes it). Locally: `docker compose -f compose/compose.yaml ps web` and `curl -s http://127.0.0.1:8080/version`.
2. Open the browser's developer tools on the page: the Console for Content-Security-Policy errors, and the Network tab for each request's status. Or use `curl -sI <url>` and `curl -sI <url>assets/<file>.js`.
3. Match what you see:

| Symptom | Cause | Fix |
|---|---|---|
| the pod restarts, its log says `Read-only file system` | no writable `/tmp`: the pod spec lacks the emptyDir (locally, the tmpfs) | mount an emptyDir at `/tmp` |
| the pod doesn't start, `nginx: [emerg]` in its log | a configuration error that `nginx -t` at build time didn't catch (for example a missing include after an edit) | roll back the image; fix `apps/web/nginx.conf` and rebuild |
| 404 for `assets/*.js` or `*.css` | the page's prefix doesn't reach this pod, or the path has characters the server doesn't serve (a prefix segment other than letters, digits, `_ . ~ -`) | route the prefix to the web service; keep preview prefixes plain (`/pr-12/`) |
| "מתחברים…" forever; the WebSocket gets `400` | the game refused the upgrade: the page's origin isn't in its `ALLOWED_ORIGINS`, or no game pod is ready | add the origin; check the game pods ([game runbook](game.md)) |
| the WebSocket gets `404`, or the web server's own 404 page | `<page prefix>socket.io` isn't routed to the game, or the game's `SOCKET_PATH` doesn't match it | route the socket path to the game; set `SOCKET_PATH` to the prefix plus `socket.io` |
| a `Content-Security-Policy` error in the console | something the page loads isn't from its own origin (or is a `data:` font) | ship it as a file of the build, or change the policy in `nginx.conf` (ADR 0029) |
| during a rollout, the notice "המשחק מתעדכן לגרסה חדשה…" (the game is updating) and the page reloads by itself, a few times; 404s for `assets/*` in the Network tab | old and new pods side by side: the page came from one version, a file it needs was asked of the other (the load balancer's stickiness missed: a first visit, or a cookie for a pod that's gone; Traefik, on kind and the server, has none) | nothing: the page tries again after 1 s, then 2, 4 and 8 s, then every 15 s, and loads once its files are there; it ends with the rollout ([ADR 0147](../adr/0147-a-page-that-meets-a-version-mix-reloads-itself.md)) |
| the notice "הדף לא נטען כמו שצריך" (the page didn't load properly) with a reload button | the page kept failing to load its files for 3 minutes: a rollout stuck half way (new pods never ready), or a release whose page names files its image doesn't have | `kubectl rollout status deploy/web`; `curl -sI <url>` for the page, then `curl -sI <url>assets/<file>` for each file it names, against each pod; roll a broken release back |
| the notice "יש גרסה חדשה של המשחק" (there's a new version) with a reload button, on a page that was already running | a file the running page asked for later wasn't there: its version is gone from every pod | expected after a rollout, for a page opened before it; the reload keeps the seat (it resumes by token) |
| a blank page and no notice; 404s for `assets/*` | the page has no `recover.js` (a build from before ADR 0147), or `recover.js` itself failed to load | it ends when the rollout does; `curl -sI <url>recover.js` must give 200 with `Cache-Control: no-cache` |
| 502s or refused connections for a few seconds on every deploy or node drain | the pod stopped before the load balancer dropped it: no preStop sleep, or one shorter than the deregistration | the preStop and deregistration settings in `apps/web/README.md` |
| players see the old version after a deploy | something in between caches `index.html` (a CDN or proxy that ignores `no-cache`), or the page itself came with a long `max-age` | `curl -sI <url>` must show `Cache-Control: no-cache` on the page; fix the layer that adds caching |
| the reconnecting banner never clears | the game is down, or Redis lost the room | [game runbook](game.md); a lost room shows "אי אפשר לחזור לחדר" (can't get back into the room) |
| the lobby's link button copies instead of opening the phone's share sheet, or says the link is selected to copy by hand | the page is on plain HTTP: browsers give the share sheet and the clipboard only to HTTPS pages (and localhost) | expected on an HTTP address; the link is written out in the lobby, and the QR code carries it. For the share sheet, serve the page over HTTPS |
| after a reload mid-round, the answer locked in doesn't show again, though the results count it | the game pods run a version from before ADR 0122 (their `room:resume` reply has no `myAnswer`), or the read of the round's answers failed (a `couldn't read the player's locked answer` warning in the game's log, with `game_redis_errors_total` rising) | it ends when the rollout does; for Redis errors, the [game runbook](game.md). The answer itself is safe: the game holds it in Redis |
| the end screen's "משחק חוזר עם אותם שחקנים" (a new game with the same players) shows the "unavailable" note after about 12 s | the game pods run a version from before ADR 0123: they never acknowledge `room:rematch` | it ends when the rollout does; meanwhile "למשחק חדש" and a room code still work. If it persists, the [game runbook](game.md) |
| works on Wi-Fi, not on mobile data (or the reverse) | a proxy or firewall dropping WebSockets | test with the bots from that network; the load balancer must allow WebSocket upgrades on the game's path |

## Fix

The UI holds no state of its own beyond the player's seat in `localStorage`, so redeploying it is always safe. Stopping a pod is graceful: SIGQUIT finishes the downloads in flight. A page already open keeps running on the files it has. During a rollout, a page that meets a mix of versions reloads itself, and one that's already running and needs a file its version no longer has shows a reload button; either way the player keeps the seat (ADR 0147). Changes to `ALLOWED_ORIGINS` or `SOCKET_PATH` are game settings (a PR to its values).

## Verify

- `/version` shows the expected SHA, and the page loads on a phone with no console errors. The home screen's buttons become active once it's connected.
- A quick-play game with the bots (`docker compose -f compose/compose.yaml run --rm bots synthetic --game-mode quickplay --players 2` locally) reaches the end screen in the browser.

## Roll back or escalate

- A bad UI release: roll the image back. Players get the old page on their next load, because `index.html` is revalidated every time.
- Connection problems that aren't the UI's: the game's runbook.

## Prevention

- `make web-image-smoke` on every change to `apps/web`: the contract, the build stage's Node (the release `.mise.toml` pins), the caching rules, the security headers, no inlined fonts, `recover.js` first in the page's head and served at any prefix, a missing asset's 404 with `no-store`, a graceful stop with a download in flight.
- The browser tests' `rollout.spec.ts` makes the page's files 404 and checks that the page reloads itself and the player keeps the seat.
- `make smoke` checks that the local stack's nginx serves the UI at `/`.
- The browser tests (`make e2e`, the `e2e` check: [e2e.md](e2e.md)) play the UI in Chromium, Firefox and WebKit, and fail on any CSP violation or uncaught error on the page, and on any WCAG 2 A or AA violation axe-core finds on a screen of a game ([ADR 0126](../adr/0126-axe-checks-every-screen-in-the-browser-tests.md)).
