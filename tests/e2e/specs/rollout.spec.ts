// A version mix during a rollout (ADR 0147): while old and new web pods serve side by side, a page from
// one version can ask a pod of the other for its hashed script and get a 404, which used to leave a blank
// page. Route interception plays that pod here. The page's recover.js shows a notice and reloads the page,
// the reload gets the script, and a seat survives it. A file that fails after the page has loaded never
// reloads the page under the player: the notice offers a button instead.
import type { Page } from "@playwright/test";
import { expect, loadPage, seat, startGame, test } from "../support/game";

/** The page's own script, under any prefix: assets/index-<hash>.js. */
const ENTRY = /\/assets\/index-[A-Za-z0-9_-]+\.js$/;
/** Any screen of a game: the header's round line. */
const IN_GAME = /^סיבוב \d+ מתוך \d+$/;

/**
 * The page's next load meets a version mix: each request for its script answers 404, as a pod of the other
 * version would, with nginx.conf's Cache-Control for a missing asset. (WebKit asks twice in one load: its
 * preload scanner, then the script element.) Later loads get the server's file. Returns how many page loads
 * have started since, and how many 404s went out.
 */
async function nextLoadMissesItsScript(page: Page): Promise<{ loads: () => number; missing: () => number }> {
  let loads = 0;
  let missing = 0;
  page.on("request", (request) => {
    if (request.isNavigationRequest() && request.frame() === page.mainFrame()) loads += 1;
  });
  await page.route(ENTRY, async (route) => {
    if (loads <= 1) {
      missing += 1;
      await route.fulfill({ status: 404, headers: { "Cache-Control": "no-store" }, contentType: "text/plain", body: "not found\n" });
    } else {
      await route.continue();
    }
  });
  return { loads: () => loads, missing: () => missing };
}

test("a page whose script a pod doesn't have says so, reloads itself and plays", async ({ page }) => {
  const mix = await nextLoadMissesItsScript(page);
  // The page's clock is held from its first script on, so recover.js's 1 s wait can't run out while the notice
  // is checked, however slow the machine. Holding the reload's request instead left a navigation pending, and
  // Playwright waits for a pending navigation before it looks for an element: on a loaded machine whose checks
  // took over a second, each side waited for the other until the check timed out (#424).
  await page.clock.install();
  await page.clock.pauseAt((await page.evaluate(() => Date.now())) + 1000);

  await loadPage(page, "/");
  const notice = page.locator("#recover");
  await expect(notice).toBeVisible();
  // What it renders, its hidden parts left out: the one message, and no button.
  await expect(notice).toHaveText("המשחק מתעדכן לגרסה חדשה. הדף ייטען מחדש בעוד רגע.", { useInnerText: true });
  await expect(page.getByRole("button", { name: "טעינה מחדש" })).toBeHidden();
  expect(mix.loads(), "no reload while the clock is held").toBe(1);
  await page.clock.resume();
  await expect.poll(() => mix.loads(), { message: "the page reloads by itself" }).toBe(2);

  await expect(page.getByRole("button", { name: /^פתיחת חדר/ })).toBeEnabled();
  await expect(notice).toBeHidden();
  expect(mix.missing(), "the script was missing on the first load").toBeGreaterThan(0);
  expect(mix.loads(), "one reload of its own").toBe(2);
  // recover.js ends the run in the page's load event, and the page is in use before that event: it waits for
  // the page's fonts too, which can still be arriving once the WebSocket is up and the button enabled (#424).
  await page.waitForLoadState("load");
  expect(await page.evaluate(() => sessionStorage.getItem("rarebit.recover")), "a load that succeeds ends the run").toBeNull();
});

test("a reload mid-game that meets a version mix gets back the same seat", async ({ host, guest }) => {
  await startGame(host, guest);
  const before = await seat(guest.page);
  const mix = await nextLoadMissesItsScript(guest.page);

  await guest.page.reload();

  await expect(guest.page.getByText(IN_GAME)).toBeVisible();
  await expect(guest.page.locator("#recover")).toBeHidden();
  expect(mix.missing(), "the script was missing after the player's reload").toBeGreaterThan(0);
  expect(mix.loads(), "the player's reload, then one of the page's own").toBe(2);
  const after = await seat(guest.page);
  expect(after.roomCode).toBe(before.roomCode);
  expect(after.playerId).toBe(before.playerId);
  await expect(host.page.getByText(IN_GAME)).toBeVisible();
});

test("a file missing after the page has loaded never reloads it: the notice offers a button", async ({ host, guest }) => {
  await startGame(host, guest);
  const before = await seat(guest.page);
  let pageLoads = 0;
  guest.page.on("framenavigated", (frame) => {
    if (frame === guest.page.mainFrame()) pageLoads += 1;
  });

  // A file the page asks for once it's running, and no server has: what a lazily loaded part of the page
  // meets after a rollout. The server's real 404.
  await guest.page.evaluate(() => {
    const link = document.createElement("link");
    link.rel = "stylesheet";
    link.href = "./assets/later-Ab12Cd34.css";
    document.head.append(link);
  });
  const notice = guest.page.locator("#recover");
  await expect(notice).toBeVisible();
  await expect(notice).toHaveText("יש גרסה חדשה של המשחק. אפשר לטעון מחדש כשנוח, ותחזרו לאותו מקום במשחק. טעינה מחדש", {
    useInnerText: true,
  });
  const button = guest.page.getByRole("button", { name: "טעינה מחדש" });
  await expect(button).toBeVisible();
  // No reload of its own is coming: recover.js keeps a run in sessionStorage before it schedules one, in
  // the same step that shows the notice.
  expect(await guest.page.evaluate(() => sessionStorage.getItem("rarebit.recover")), "no reload scheduled").toBeNull();
  expect(pageLoads, "no reload under the player").toBe(0);
  await expect(guest.page.getByText(IN_GAME)).toBeVisible();

  await button.click();
  await expect.poll(() => pageLoads, { message: "the button reloads the page" }).toBe(1);
  await expect(guest.page.getByText(IN_GAME)).toBeVisible();
  await expect(notice).toBeHidden();
  const after = await seat(guest.page);
  expect(after.roomCode).toBe(before.roomCode);
  expect(after.playerId).toBe(before.playerId);
});
