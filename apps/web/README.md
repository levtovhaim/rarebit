# web

The game on a phone: Hebrew, right to left, one hand. React + Vite, built to static files. Each player's phone talks to the game server over Socket.IO, as a client of its protocol ([ADR 0020](../../docs/adr/0020-game-client-protocol.md)). Decisions: ADRs [0026](../../docs/adr/0026-web-ui-static-bundle-from-the-snapshot.md) (the build), [0027](../../docs/adr/0027-web-image-nginx-any-path.md) (the image), [0028](../../docs/adr/0028-web-caching.md) (caching), [0029](../../docs/adr/0029-web-security-headers.md) (security headers), [0126](../../docs/adr/0126-axe-checks-every-screen-in-the-browser-tests.md) (the accessibility check) and [0147](../../docs/adr/0147-a-page-that-meets-a-version-mix-reloads-itself.md) (a version mix during a rollout). Operating it: [runbook](../../docs/runbooks/web.md).

## The screens

| Screen | When | What's on it |
|---|---|---|
| Home | no room | the nickname, open a private room, quick play, join with a code (a `?room=CODE` link fills it in); while the phone's keyboard is up, only the heading, the field and the buttons (below) |
| Lobby, private | before the game | the room code (one notebook square per character, read aloud easily), a QR code of the join link, the link written out, a button that sends it (the share sheet, else a copy, and says which), the players, the host's start button |
| Lobby, quick play | waiting for players | the players, and the countdown once enough are connected; until the game starts, a button to play now against bots, שחקו נגד בוטים, with its hint (bots take the free seats and the game starts at once, ADR 0127): it sends `quickplay:bots`, and is gone once the bots are in |
| Round | `round` | the letter and the category, the timer, the answer field in the thumb zone, and on a touchscreen the game's Hebrew keys under it (below); above it, once an answer is taken, the answer locked in: the text as the game stored it, `✓ נקלטה`, and that it can be changed until the time is up (shown again after a reload or a reconnect, ADR 0122); under the field, "האם התכוונתם ל־X?" when the game has a list word close to the answer just sent (ADR 0050), with כן, לתקן (sends X) and לא, להשאיר את שלי; "eliminated, your points are kept" for a player out of the game |
| Vote | `voting` | each unknown answer, accept or reject |
| Results | `results` | every answer with its verdict as a mark and a word, the points, strikes, under a refused word why it doesn't count (`reason: "refused"` on its line, ADR [0194](../../docs/adr/0194-a-category-can-refuse-anothers-words.md): a raw plant is no food), the standings, and the time to the next round; after the last round the same, named as the last, with the time to the final ranking |
| End | `ended` | the winners (a tie shows them all), the standings; a new game with the same players, with who is already waiting there and "במשחק החוזר" beside them in the standings (ADR 0123); a new game from home |
| Reconnecting | the connection dropped, or the server drains | a banner over the screen; the game goes on underneath once the player is back. Its way home asks first during a game, as יציאה does (below) |
| Lost | the room can't be rejoined | what happened, and the way home |
| Privacy and terms | the address ends in `#privacy` (the home screen's header links to it) | who runs the site and how to write to them, what the game keeps and for how long, what stays on the phone, what isn't done, the player's rights, a few lines for children and parents, and the terms of use (`src/legal.ts`, its text in the locale); a link back. It shows over any screen while the connection stays up, and needs no server route: the fragment never reaches nginx, so it works under any path prefix |
| Accessibility statement | the address ends in `#accessibility` (the home screen's header links to it) | the standard aimed at, what was done, what isn't good yet, and where to write about a problem; the same page otherwise |

**Bots** (ADR 0127): the snapshot marks a bot (`bot: true`; a game from before bots sends nothing, read as a person). Wherever a screen names a player, a bot has a בוט tag beside its name, like the host and "you" tags: the lobby, a round's results and standings, an answer being voted on, the final ranking and its winners. Results lines and vote items carry only a player id, so the tag is looked up in the room's players (`src/bots.ts`).

**Leaving a game** (ADR 0131): a quiet יציאה (leave) at the end of the top line of a round, the vote, the results and the final ranking, away from the answer field and the timer. During a game it asks first in a modal dialog at the bottom of the screen, לצאת מהמשחק? (the points stay in the ranking, no coming back and no winning; alone with bots, the game ends), with להמשיך לשחק (keep playing) first and focused; Escape keeps the seat too. The dialog sits above the screens (`App.tsx`), so a new phase behind it doesn't close it. Leaving sends `room:leave` (again if its reply is lost, but never once it went home; after the reconnect if one is under way, at most 5 s), forgets the seat, and goes home; the room's broadcasts that still arrive are ignored. Unless the game said yes, the connection is replaced by one that holds no seat, so a late reply or a resume that lands after going home can't touch the next seat. The standings rank a player who left after everyone who stayed, with their points and a יצא/ה (left) tag (`src/leave.ts`).

**Mute and report** (ADR 0134, `src/moderation.ts`): a ⋯ at the end of each other person's line in the lobby and the standings (none on bots or on your own line) opens a dialog at the bottom of the screen with השתקה (mute) first and focused, דיווח (report) as a separate tap, and סגירה (close). Mute is this browser's only: the game isn't told. Every screen then shows שחקן/ית מושתק/ת instead of that player's nickname and מוסתר instead of a written answer, in the lists, the vote, the results, the winners and the rematch line, until the room ends; the same button unmutes. Report sends `player:report` (again if its reply is lost; the game acknowledges a repeat without a second report) and the button then reads דיווחתם (reported). Both lists are kept for the room in `localStorage`, next to the seat, so a reload keeps them; a new room or leaving clears them (`src/session.ts`). A refused report shows the game's error in the dialog; `too_many_reports` has its own text.

**What the law asks of these pages** (ADR [0197](../../docs/adr/0197-what-israeli-law-asks-of-the-site.md)): the privacy page names who runs the site (`operator` in the locale) and gives a private address (`CONTACT_EMAIL` in `src/legal.ts`); a unit test refuses a placeholder. A line under the nickname field says who sees it. The accessibility statement claims only what `tests/e2e` proves, and names what isn't good yet. Whoever reads the mailbox follows [the runbook](../../docs/runbooks/site-requests.md); [the database record](../../docs/data-record.md) is the summary of what is kept.

**The privacy notice states only what the code does.** Its text, in the locale's `legal` section (`src/locales/he.ts`), lists the files it reads from (the game's Redis keys and TTLs, its logs, nginx's access log, how long the server keeps log files, what the browser keeps, Redis without disk, no sticky cookie); a change to any of them changes the page in the same pull request, with its date.

**Every player-facing string is in one locale** (ADR [0136](../../docs/adr/0136-the-web-ui-strings-in-one-locale-map.md)): `src/locales/he.ts`, keyed by id, with its `lang` and `dir`. The screens read it through `src/copy.ts` (`T`, `errorText`, `verdictText`). `index.html` holds `%LOCALE_*%` placeholders for its language, direction, title, description and `<noscript>` text, which the build fills from the locale (`vite.config.ts`). A Hebrew letter in any other file under `src/`, or in `index.html`, fails a unit test.

Every screen renders from the room snapshot the server pushes. The app adds only what the server doesn't keep for this player: the connection, the answer sent and any suggestion for it (an `answer:suggest` for an older answer or round is dropped), the votes cast.

**The vote** (ADR [0193](../../docs/adr/0193-every-vote-counts-and-the-vote-ends-when-everyone-has-voted.md)): its screen says that a tie rejects, and the results show the count beside the verdict (`votes` on a result line: "2 בעד, 1 נגד", or that nobody voted), in the player's own line for a screen reader too. A game from before it sends no count, and none is shown. When everyone has voted, the game moves the vote's deadline to now: the timer keeps its squares and runs out.

## The design

A squared school notebook, the paper the game is played on:
- **Palette:** paper `#FBFCFE`, a faint blue grid `#C7D6EC`, graphite text `#26282C`, ballpoint ink `#2340B8` for the letter and the actions, a red pen `#C8102E` for strikes and the last seconds, a highlighter `#FFE14D` for "you".
- **Type, all with real Hebrew glyphs, self-hosted:** Karantina (display: the letter, titles, answers being voted on), IBM Plex Sans Hebrew (text), IBM Plex Mono (room codes, scores, the seconds). The font files are split by script, so a phone downloads only the ones it uses.
- **The timer:** one notebook square per second of the phase, crossed out as time passes, and the seconds beside it. It's drawn from the server's deadline and clock (`serverNow`), never from the phone's. In a round's last 5 seconds, the number grows, gains a "!" and turns red, and the remaining squares get a red outline and grow.
- **Reduced motion:** with `prefers-reduced-motion: reduce`, nothing on the page animates or transitions (one rule in `src/styles.css` covers every element, so a new animation is covered too); a change of state shows at once. The last seconds still stand out without the pulse, by size and shape: larger squares with a thicker outline, a larger number with a "!". The browser tests check both on Chromium, Firefox and WebKit (`tests/e2e/specs/motion.spec.ts`).
- **Never by color alone:** verdicts carry a mark and a word (✓ correct, ✗ incorrect, accepted or rejected by vote, – no answer, ⊘ blocked); strikes are ✗ marks and the word.
- **The tab's title** leads with the room code while the player is in a room (`K7Q2MX · טיק טאק אות · ארץ עיר`, `src/title.ts`), so the game's tab stands out among others; leaving the room, or losing the seat, puts the page's own title back.
- **Phones:** designed at 360–414 px, tap targets of 44 px or more, the answer field and the buttons at the bottom within thumb reach (and above the keyboard: `interactive-widget=resizes-content`), safe-area insets, no horizontal scroll.
- **Typing an answer on a phone** ([ADR 0145](../../docs/adr/0145-the-game-s-own-hebrew-keys-for-answers-on-a-touchscreen.md)): on a touchscreen (`(pointer: coarse)`), a round shows the game's own keys at the bottom of the screen (`src/Keyboard.tsx`, `src/keys.ts`): the Israeli layout with the final letters from the locale, a backspace that repeats while held, a geresh, a hyphen, a space and the send key; the round's letter is marked on its key, and a pressed letter shows above the finger. The answer field stays a real input with `inputmode="none"`, and the keys never take its focus, so its caret, a hardware keyboard and Enter work as before. The round's sheet is fixed to the visible part of the screen (`src/viewport.ts`, from the VisualViewport API) above the keys, so the header, the letter, the category, the timer and the field stay in view and in place for the whole round. A switch above the field ("למקלדת הטלפון" / "למקלדת המשחק") moves to the phone's own keyboard and back, kept in `localStorage`. The field asks any device keyboard for a Hebrew answer: `lang`, `dir`, no autocomplete, autocorrect, capitals or spellcheck, and `enterkeyhint="send"`. A computer gets the field alone.
- **Typing on the home page:** the nickname and the room code keep the phone's own keyboard: a nickname may be Latin letters and digits, and a code is Latin capitals and digits, which the game's Hebrew keys don't type. While that keyboard is up on a touchscreen, the home stacks from the top and stops there (`.sheet-typing` in `src/styles.css`): the heading gets smaller, the tagline and how a game goes step aside, the buttons drop their second lines and leave the sticky bottom of the screen (which on a screen that short covered the field), so the field and the buttons after it stay in view above the keyboard, on Android, where the page shrinks to the part above it, and on iOS, where it doesn't. The page tells the keyboard is up from the visible part's height (`useKeyboardUp` in `src/viewport.ts`: 150 px shorter than its tallest at that width, so a browser's own bars don't count and a pinch zoom changes nothing), not from a field's focus: focus moves the moment a finger lands on a button, and a layout that changed then would move the button from under the finger. The nickname field has `autocomplete="nickname"`, no autocorrect, capitals or spellcheck, and `dir="auto"` once it has text, so a Latin nickname reads left to right; its Enter key reads `done` and closes the keyboard to show the choice, or `go` and joins when a join link brought a room code. The code field gets capitals, no autocorrect or spellcheck, and `go`; no digits-only keyboard, since a code has letters too. It takes English letters and digits only (`normalizeCode` in `src/location.ts`): a key a code can't have, such as a Hebrew keyboard's letter, doesn't get in, and the line above the field ("have a code?") says the code is in English letters and digits until the next English key. The note takes that line rather than one of its own, so the home's height doesn't change while the keyboard is up.

## Accessibility

- **A new screen takes focus to its heading** (`src/screen.ts`). The game changes screen by itself (a round ends on time, then the vote, the results, the final ranking), and the screen that unmounts takes the focused element with it; left alone, focus falls back to the page and a screen reader says nothing. So when the screen changes, focus moves to the new screen's `<h1>` (made focusable by script only, `tabindex="-1"`, so Tab skips it, and shown without a ring): a screen reader reads the heading, and reading goes on from the top of the new screen. The exception is a screen that put focus inside itself: a round's answer field (`autoFocus`), so the player can type at once; its label says the category and the letter. Nothing moves on the first screen of a page load.
- **The results' heading carries the player's own line** as its description (`aria-describedby`): the answer, the verdict in words, the points or the strike, read with the heading, before everyone else's lines.
- **Live regions,** for what changes inside a screen: the timer speaks once, at 5 seconds left (`aria-live`, not every second); errors are `role="alert"`; the connection state, the nickname rule, the answer taken, "did you mean …?", the link copied, the rematch hint and the reconnecting banner are polite live regions or `role="status"`.
- **Names for what's drawn:** the room code's boxes and the round's letter are hidden from screen readers, and a heading says them instead (the code spaced out, to be read letter by letter); the QR code is an image with a label; strikes are `role="img"` with "N פסילה" as their name, not the ✗ marks.
- **Checked on every pull request** that touches the UI: the browser tests run axe-core's WCAG 2 A and AA rules on every screen a game reaches, and check where focus goes on each screen change ([ADR 0126](../../docs/adr/0126-axe-checks-every-screen-in-the-browser-tests.md), [runbook](../../docs/runbooks/e2e.md#an-axe-failure)). axe finds only part of what a screen reader user meets; a pass with VoiceOver and TalkBack is still to do.
- **The focus is never hidden** (ADR [0197](../../docs/adr/0197-what-israeli-law-asks-of-the-site.md)): the actions stick to the bottom of the screen in the lobby, the results and the information pages, so a control that takes focus scrolls clear of them (`scroll-margin` in `styles.css`; WebKit and Firefox need `useFocusInView` in `src/screen.ts`). The home's follow the nickname field, and on a screen under 480 px high none stick.
- **At a 400% zoom** (320 by 256 CSS pixels) every screen reflows to one column, and a round's letter, category and clock shrink to a line each so the answer field stays in view. `tests/e2e/specs/accessibility.spec.ts` plays a round from the keyboard alone, and a game at that zoom.

## How it connects

- **To the game:** WebSocket only, at `<page path>socket.io`. Served at `/` that's `/socket.io`, at `/pr-12/` it's `/pr-12/socket.io`, so the game's `SOCKET_PATH` must match. The build uses relative asset URLs, so one build works at any path.
- **Back into a room:** the seat (room code, player id, token) is kept in `localStorage`. After a reload, a dropped connection or `server:draining`, the app waits a random 0–2 s, reconnects and sends `room:resume`. Each resume rotates the token, and the app keeps the new one. A phone that wakes up reconnects at once.
- **A version mix during a rollout** ([ADR 0147](../../docs/adr/0147-a-page-that-meets-a-version-mix-reloads-itself.md)): while old and new pods serve side by side, a page from one can ask the other for a file it doesn't have and get a 404. The load balancer's stickiness keeps most players on one pod; `public/recover.js` handles the rest. It is a plain script, the first thing in the page's head, outside the bundle, so it runs even when the bundle doesn't arrive. When a script or stylesheet under `assets/` fails to load before the page has loaded, it shows a notice ("המשחק מתעדכן לגרסה חדשה…") and reloads the page after 1 s, then after 2, 4 and 8 s, then every 15 s; after 3 minutes of failed loads it stops and shows a reload button instead. Once the page is running, a failed file (a lazy chunk, say) never reloads by itself: it shows a notice with the button, since the player may be in a round. A reload keeps the seat: it resumes by token (above). The count of tries is kept in `sessionStorage` for the tab and cleared on a page that loads. The notice is in `index.html` (`#recover`), filled from the locale like the rest of the page shell.
- **Lost pushes:** if a deadline passes by 1.5 s with no new state, the app asks with `room:sync`.
- **Retries:** answers and votes are resent once (the server keeps the last one). When the connection drops before the reply, the send fails at once and goes again as soon as the next connection is back: socket.io-client may have held it back unsent (it does when it finds the connection dead at the moment of sending, after the clock jumped or the tab slept). On a live connection, after 6 s without a reply. Joins never are.
- **Origins:** the game must list the page's origin in `ALLOWED_ORIGINS`.
- **Sharing the link** (`src/share.ts`): the link is the page's own address with `?room=CODE`, so it keeps the page's path prefix. Browsers give the share sheet and the clipboard only to a secure context (HTTPS, or localhost). On a plain-HTTP address (the load balancer listens on HTTP only today; a phone reaching a laptop by its network address) neither exists: the button copies the link shown in the lobby with the browser's copy command, and where even that fails, selects it and tells the player to copy it.

## Run it locally

`make up` serves the UI from its image at http://127.0.0.1:8080, behind the stack's nginx with the game ([compose/](../../compose/README.md)). To see a game without other people, have the bots join quick play: `docker compose -f compose/compose.yaml run --rm bots synthetic --game-mode quickplay --players 2`, after joining quick play in the browser.

While changing the UI, the Vite dev server reloads on every edit, against the same stack:

```bash
cd apps/web && npm ci && npm run dev    # http://localhost:5173, proxies /socket.io to the stack's nginx
```

The stack's game accepts `http://localhost:5173`. The dev server sends none of the image's headers, so a Content-Security-Policy problem shows only on the image.

## The image

`apps/web/Dockerfile` ([ADR 0027](../../docs/adr/0027-web-image-nginx-any-path.md)): `vite build` in the Node builder (the release `.mise.toml` pins, which `make web-image-smoke` checks), then nginx-unprivileged serving `/srv/web` with [nginx.conf](nginx.conf). The base is the slim variant (no curl, no optional nginx modules), plus pinned Alpine security updates it doesn't have yet ([ADR 0031](../../docs/adr/0031-web-image-slim-base-with-pinned-alpine-updates.md)); the image is about 15 MB unpacked.

- **How it runs:** nginx is PID 1, as uid 101, with one worker.
  - The root filesystem is read-only; only `/tmp` is writable (a tmpfs, or an emptyDir in Kubernetes).
  - The configuration and the files belong to root, and nginx can't change them.
  - It listens on 8080 for the UI and the probes, and on 9113 for `/metrics`.
  - Its stop signal is SIGQUIT, nginx's graceful stop: it refuses new connections at once and finishes downloads in flight, for up to 10 s.
- **Any path prefix:** `/` and `/pr-12/` serve the same page, and `/pr-12/assets/<file>` the same files. `/pr-12` redirects to `/pr-12/`. Anything else is 404.
- **Caching** ([ADR 0028](../../docs/adr/0028-web-caching.md)):
  - hashed assets are cached for a year (`immutable`);
  - `index.html` is revalidated on every load (`no-cache`, then a 304 when unchanged), and so is `recover.js`, which has no hash in its name;
  - a missing file under `assets/` is a 404 with `no-store`, so no browser or cache keeps the miss a rollout can cause (ADR 0147);
  - text files are precompressed, and nginx sends the `.gz` copy to clients that accept gzip.
- **Security headers** ([ADR 0029](../../docs/adr/0029-web-security-headers.md)): every response on 8080, errors and redirects included, carries a strict Content-Security-Policy (same origin only), `nosniff` and `no-referrer`.
- **The contract:**

  | Port, path | Answers |
  |---|---|
  | 8080 `/healthz`, `/readyz` | 200 while nginx accepts connections. After SIGQUIT it closes its socket, so the probe fails. |
  | 9113 `/metrics` | Prometheus gauges from nginx's connection counters. 8080 answers `/metrics` with 404. |
  | 8080 `/version` | `{"version":"<git sha>","nginx":"1.31.7"}` |

  Access logs are JSON lines on stdout, with the version and the path without its query string (join links carry the room code). nginx's own messages go to stderr in its plain format.

```bash
make web-image-smoke    # build rarebit-web:dev and check all of the above, run non-root and read-only
```

## Settings the deployment must get right

The image can't do these alone; the chart sets them (ADRs 0027 and 0028).

| Setting | Value | Why |
|---|---|---|
| `lifecycle.preStop` | `sleep` for about 15 s | nginx refuses new connections the moment it gets SIGQUIT. The sleep keeps it serving while the Service and the load balancer drop the pod. |
| ALB deregistration delay | 15 s or less | It must end before the preStop does. |
| `terminationGracePeriodSeconds` | about 30 s | More than the preStop plus nginx's 10 s limit on a drain. |
| The stop signal | keep the image's (SIGQUIT) | SIGTERM stops nginx at once and cuts downloads off. |
| `/tmp` | an `emptyDir` | The root filesystem is read-only. |
| Probes | liveness `/healthz`, readiness `/readyz`, port 8080 | No dependencies: the files are in the image. |
| Metrics | the Service's metrics port 9113, never in the Ingress | `/metrics` isn't for the public. |
| Rollouts | behind the ALB, stickiness on the web target group (`lb_cookie`, 1 h); behind Traefik, none (ADR 0187) | Old and new pods side by side: a page from one asking the other for its assets gets a 404. Stickiness keeps most players on one pod; the page reloads itself for the rest (ADR 0147). |

## Build and test

```bash
make web    # npm ci (scripts disabled), tsc type check, unit tests, vite build to dist/
```

The unit tests cover the logic the screens rely on:
- where the app lives (base path, socket path, join links, room codes from links);
- the server's clock and the timer's squares;
- the state reducer (seating, a new phase, a new round forgetting the sent answer and votes, a late snapshot of another room, a resume with its rotated token, the seat back after a reload, a lost room);
- the connection's resends: an answer whose connection drops before its reply goes again as soon as the next connection is back; on a live connection, after 6 s without a reply; an answer that got its reply, never;
- the copy: a Hebrew message for every error code the game's README lists (a code that isn't one of the locale's own keys, such as `constructor`, gets the generic message), and a mark and a word for every verdict;
- the locale: no Hebrew letter in a source file outside `src/locales/` or in `index.html`; the page shell filled from it with its `lang` and `dir`, escaped for HTML; a placeholder it has no value for fails;
- bots: the lobby's button (only in quick play before the game, with no bot yet and a seat free) sends `quickplay:bots` and shows a refusal; the בוט tag is beside every bot, and beside no person, in each list that names players;
- the rollout guard (`public/recover.js`, run in a sandbox with a fake window, storage and clock): which failed files count, the waits between reloads and when it gives up, one reload per page load, the count cleared by a page that loads, a stored count that is stale, from the future or not a count, no `sessionStorage`, a failure after the page loaded (a notice and the button, no reload); and that it is the first script in `index.html`'s head, with each of its notice's texts filled from the locale.

The build is about 93 KB of JavaScript and 4 KB of CSS, gzipped, plus `recover.js` (about 2.5 KB) and the font files a phone needs (each one a file, never inlined: ADRs 0028 and 0029).

In browsers, `tests/e2e` plays two players through a private room, a game, a reload and a clock that jumps forward as an answer goes, the game's keys and the switch to the phone's keyboard (`keyboard.spec.ts`), the home page with the phone's keyboard up, opened the Android way and the iOS way at 375×812 and 375×667, and a room code typed on a Hebrew keyboard (`home-keyboard.spec.ts`), a rollout's missing files (`rollout.spec.ts`: the page's script a 404 on the home screen and on a reload mid-game, then a missing stylesheet once the page runs), and one player against bots in quick play, in Chromium, Firefox and WebKit at phone size, against the whole stack (`make e2e`, [runbook](../../docs/runbooks/e2e.md), ADR 0119).
