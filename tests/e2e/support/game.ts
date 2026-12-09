// Two players, each in its own browser context (its own storage, its own WebSocket), and the steps of a
// game as a player takes them: through the page's labels and roles, in Hebrew, as on a phone.
import { test as base, errors, expect, type Browser, type BrowserContext, type Locator, type Page, type TestInfo } from "@playwright/test";

export interface Player {
  context: BrowserContext;
  page: Page;
  nickname: string;
}

/** The phases of a game can take a round, a vote and the results, and the stack can be a slow CI runner. */
export const PHASE_TIMEOUT = 45_000;

type Check = (testInfo: TestInfo) => void;

/**
 * What must never happen on a page: a Content-Security-Policy violation (the web image's strict policy
 * blocking something the UI needs, ADR 0029) or an uncaught error. Collected for the whole context,
 * across reloads; returns the check a test runs at its end.
 *
 * Playwright's own screenshots add a style element, and WebKit reports it as a CSP violation. So the
 * check fails only a test that passed until then (a failed test's screenshot comes before it), and no
 * test takes a screenshot of its own.
 */
async function watch(context: BrowserContext, who: string): Promise<Check> {
  const problems: string[] = [];
  await context.exposeFunction("__e2eCspViolation", (what: string) => problems.push(`${who}: CSP violation: ${what}`));
  await context.addInitScript(() => {
    document.addEventListener("securitypolicyviolation", (e) => {
      const report = (window as unknown as { __e2eCspViolation(what: string): void }).__e2eCspViolation;
      report(`${e.effectiveDirective} blocked ${e.blockedURI || "inline"}`);
    });
  });
  context.on("weberror", (err) => problems.push(`${who}: uncaught error: ${err.error().message}`));
  return (testInfo) => {
    if (testInfo.status === testInfo.expectedStatus) {
      expect(problems, "no CSP violation and no uncaught error on the page").toEqual([]);
    } else if (problems.length > 0) {
      testInfo.annotations.push({ type: "page problems (after the failure's screenshot, maybe its own)", description: problems.join("\n") });
    }
  };
}

async function newPlayer(browser: Browser, nickname: string): Promise<Player & { check: Check }> {
  // The project's options (device, baseURL, locale) apply to contexts the test opens, as to its own.
  const context = await browser.newContext();
  const check = await watch(context, nickname);
  const page = await context.newPage();
  return { context, page, nickname, check };
}

export const test = base.extend<{ host: Player; guest: Player }, { networkProcessKeeper: void }>({
  /**
   * WebKit ends its network process once a browser has no context left, and starts a new one for the next
   * context: between two tests, every time. On Windows that exit can stall (the process keeps its handles
   * and sockets), and a test whose context came up in that moment got no response and no error to its first
   * page load, so page.goto waited out the test (#275). One idle context in each worker's WebKit, open from
   * the worker's first test to its last, keeps one network process for all of them, as a phone's browser
   * keeps it between pages. The same stall still comes with this process alive and serving other pages, on
   * a new context's first load: openHome bounds that load and starts it again (loadPage).
   */
  networkProcessKeeper: [
    async ({ browser, browserName }, use) => {
      if (browserName !== "webkit") {
        await use();
        return;
      }
      const keeper = await browser.newContext();
      await use();
      await keeper.close();
    },
    { scope: "worker", auto: true },
  ],
  context: async ({ context }, use, testInfo) => {
    const check = await watch(context, "page");
    await use(context);
    check(testInfo);
  },
  host: async ({ browser }, use, testInfo) => {
    const p = await newPlayer(browser, "נועה");
    try {
      await use(p);
      p.check(testInfo);
    } finally {
      await p.context.close();
    }
  },
  guest: async ({ browser }, use, testInfo) => {
    const p = await newPlayer(browser, "איתי");
    try {
      await use(p);
      p.check(testInfo);
    } finally {
      await p.context.close();
    }
  },
});
export { expect };

/**
 * How long WebKit's page load may wait for the server's first response. The fake and the stack answer in
 * milliseconds, and the page's first bytes reach WebKit within about 15 ms on a Windows CI runner. A load
 * with nothing back after this long is stuck: the same patience as any expectation of the suite.
 */
const FIRST_RESPONSE_MS = 10_000;

/**
 * Loads a page, as page.goto does: until its load event. In WebKit, a load with no response from the server
 * within FIRST_RESPONSE_MS is started once more, on the same page, which keeps what the test set up on it
 * (init scripts, the clock, listeners); the new load cancels the stuck request. On Windows, WebKit sends a
 * new context's first request now and then and never gets an answer or an error: page.goto then waited
 * out the test (#275, and twice on 2026-12-08 with the keeper's network process alive). A second load with
 * no response fails the test after its own FIRST_RESPONSE_MS. Each new start is written to the test's
 * output and its report, so it is counted, not hidden. Other browsers have never shown this: there a load
 * with no answer stays a failure of the test.
 */
export async function loadPage(page: Page, path: string): Promise<void> {
  if (page.context().browser()?.browserType().name() !== "webkit") {
    await page.goto(path);
    return;
  }
  try {
    await page.goto(path, { waitUntil: "commit", timeout: FIRST_RESPONSE_MS });
  } catch (err) {
    if (!(err instanceof errors.TimeoutError)) throw err;
    const what = `no response to ${path} in ${FIRST_RESPONSE_MS / 1000} s, so it was loaded again on the same page`;
    test.info().annotations.push({ type: "webkit: a page load started again", description: what });
    console.warn(`webkit: a page load started again: ${what} (runbook docs/runbooks/e2e.md)`);
    await page.goto(path, { waitUntil: "commit", timeout: FIRST_RESPONSE_MS });
  }
  await page.waitForLoadState("load");
}

/** The home page, connected: its buttons stay disabled until the WebSocket is up. */
export async function openHome(page: Page, path = "/"): Promise<void> {
  await loadPage(page, path);
  await expect(page.getByRole("button", { name: /^פתיחת חדר/ })).toBeEnabled();
}

/** The six characters of the room code, from the lobby's heading (the boxes beside it are hidden from readers). */
export async function roomCode(page: Page): Promise<string> {
  const heading = page.getByRole("heading", { level: 1, name: /^קוד החדר:/ });
  await expect(heading).toBeAttached();
  const text = (await heading.textContent()) ?? "";
  const code = text.replace(/^קוד החדר:/, "").replace(/\s/g, "");
  expect(code).toMatch(/^[A-Z2-9]{6}$/);
  return code;
}

/** The host opens a private room; returns its code. */
export async function createRoom(host: Player): Promise<string> {
  await openHome(host.page);
  await host.page.getByLabel("הכינוי שלכם").fill(host.nickname);
  await host.page.getByRole("button", { name: /^פתיחת חדר/ }).click();
  return roomCode(host.page);
}

/** The guest types the room code on the home page and joins. */
export async function joinRoom(guest: Player, code: string): Promise<void> {
  await openHome(guest.page);
  await guest.page.getByLabel("הכינוי שלכם").fill(guest.nickname);
  await guest.page.getByLabel("קוד חדר").fill(code);
  await guest.page.getByRole("button", { name: "הצטרפות" }).click();
  await expect(guest.page.getByRole("heading", { name: "שחקנים · 2 מתוך 8" })).toBeVisible();
}

/** A private room with both players in it, started by the host: resolves when round 1 is on both screens. */
export async function startGame(host: Player, guest: Player): Promise<void> {
  const code = await createRoom(host);
  await joinRoom(guest, code);
  await host.page.getByRole("button", { name: "התחלת המשחק" }).click();
  for (const p of [host, guest]) {
    await expect(p.page.getByText(/^סיבוב 1 מתוך \d+$/)).toBeVisible({ timeout: PHASE_TIMEOUT });
  }
}

export interface RoundView {
  round: number;
  rounds: number;
  letter: string;
  category: string;
}

/** What the round screen shows: its number, the letter and the category. */
export async function readRound(page: Page): Promise<RoundView> {
  const letter = page.locator(".prompt .letter");
  await expect(letter).toHaveText(/^[א-ת]$/, { timeout: PHASE_TIMEOUT });
  const head = (await page.getByText(/^סיבוב \d+ מתוך \d+$/).textContent()) ?? "";
  const [, round, rounds] = /^סיבוב (\d+) מתוך (\d+)$/.exec(head) ?? [];
  const category = ((await page.locator(".prompt .category strong").textContent()) ?? "").trim();
  expect(category).not.toBe("");
  return { round: Number(round), rounds: Number(rounds), letter: ((await letter.textContent()) ?? "").trim(), category };
}

/** The seconds the round's timer announces ("נותרו N שניות"). */
export async function secondsLeft(page: Page): Promise<number> {
  const label = (await page.getByRole("timer").getAttribute("aria-label")) ?? "";
  const m = /(\d+)/.exec(label);
  if (!m) throw new Error(`the timer's label has no number: ${JSON.stringify(label)}`);
  return Number(m[1]);
}

/** The round's answer field, by its label ("… ב־א׳"). */
export function answerField(page: Page): Locator {
  return page.getByRole("textbox", { name: /ב־.׳$/ });
}

/** The game's own Hebrew keys, shown on a touchscreen during a round (ADR 0144). */
export function gameKeys(page: Page): Locator {
  return page.getByRole("group", { name: "מקלדת עברית" });
}

/**
 * Types an answer and sends it; resolves when the page shows it locked in (ADR 0122): the exact text,
 * ticked in words, and the field empty for a new one. The word goes into the field in one step, as from a
 * hardware keyboard: a round lasts 5 seconds here, too short for a tap a letter in a slow browser
 * (keyboard.spec.ts taps the keys). It's sent with a tap on a touchscreen, where "שליחה" is the game's send
 * key, and with a click elsewhere, where it's the field's send button.
 */
export async function answer(page: Page, word: string): Promise<void> {
  const field = answerField(page);
  await field.fill(word);
  const send = page.getByRole("button", { name: "שליחה" });
  if (test.info().project.use.hasTouch) await send.tap();
  else await send.click();
  const locked = page.getByRole("group", { name: "התשובה שלכם" });
  await expect(locked.locator(".locked-answer")).toHaveText(word);
  await expect(locked.getByText("✓ נקלטה")).toBeVisible();
  await expect(field).toHaveValue("");
}

/**
 * What the round screen shows locked in, read in one step: null when the round screen is gone (its
 * time ran out), "" when it shows no answer locked in.
 */
export async function lockedAnswer(page: Page): Promise<string | null> {
  return page.evaluate(() => {
    if (!document.querySelector("#answer")) return null;
    return document.querySelector(".locked-answer")?.textContent ?? "";
  });
}

/** The results of a round: one line per player, with the answer, the verdict and the points. */
export async function resultLines(page: Page, round: number) {
  await expect(page.getByRole("heading", { name: `תוצאות סיבוב ${round}` })).toBeVisible({ timeout: PHASE_TIMEOUT });
  return page.locator("ul.results > li");
}

/**
 * A player's line in a list of results or standings, by the nickname in its name cell (exact, so an
 * answer that happens to be a nickname, like נועה in a girls' names round, can't match it).
 */
export function lineOf(lines: Locator, nickname: string): Locator {
  return lines.filter({ has: lines.page().locator(".who, .name").getByText(nickname, { exact: true }) });
}

/** The player's seat as the page keeps it for a reload (localStorage, apps/web/src/session.ts). */
export async function seat(page: Page): Promise<{ roomCode: string; playerId: string; nickname: string }> {
  const raw = await page.evaluate(() => localStorage.getItem("rarebit.seat"));
  expect(raw, "the page keeps its seat in localStorage").not.toBeNull();
  return JSON.parse(raw!) as { roomCode: string; playerId: string; nickname: string };
}
