// The accessibility statement (#accessibility, ADR 0197), and the claims in it that no other test proves: a game
// can be played from a keyboard alone (from the home to a round's results), with the focus always visible, and at a 400% zoom nothing is cut
// off at the sides and the focused control isn't hidden. The rest of its claims are a11y.spec.ts's (axe on every
// screen, focus on a new screen) and motion.spec.ts's (reduced motion). A claim that stops being true changes the
// statement in the same pull request (apps/web/src/locales/he.ts → accessibility).
import type { Locator, Page } from "@playwright/test";
import { checkA11y, focused } from "../support/axe";
import { answerField, expect, joinRoom, loadPage, openHome, PHASE_TIMEOUT, readRound, roomCode, test, type Player } from "../support/game";
import { unknownAnswer, validAnswers } from "../support/words";

/** A screen 1280 px wide at a 400% zoom, as WCAG 1.4.10 (reflow) counts it: 320 by 256 CSS pixels. */
const ZOOMED = { width: 320, height: 256 };

/** What the focused element looks like: its outline, and whether any of it is in view and not covered. */
async function focusState(page: Page): Promise<{ name: string; ring: boolean; visible: boolean }> {
  return page.evaluate(() => {
    const el = document.activeElement as HTMLElement;
    const css = getComputedStyle(el);
    const box = el.getBoundingClientRect();
    // Its middle, and a point near each end: one of them must be the element itself, on screen.
    const points = [0.5, 0.1, 0.9].map((x) => [box.left + box.width * x, box.top + box.height / 2] as const);
    return {
      name: `${el.tagName.toLowerCase()} ${(el.getAttribute("aria-label") ?? el.id ?? "") || el.textContent}`.slice(0, 60),
      ring: css.outlineStyle !== "none" && parseFloat(css.outlineWidth) >= 2,
      visible: points.some(([x, y]) => el.contains(document.elementFromPoint(x, y))),
    };
  });
}

/**
 * WebKit on a Mac: Tab stops only on text fields, as in Safari there, until the user turns on macOS's "Keyboard
 * navigation". Option+Tab stops on every control and link without that setting, so the tests press it there.
 */
const onMacWebkit = () => test.info().project.name === "webkit" && process.platform === "darwin";

/**
 * Presses Tab until `target` has the focus, and checks that every stop on the way shows where the focus is.
 * After the last control the focus leaves the page (its body) and comes back at the top.
 */
async function tabTo(page: Page, target: Locator): Promise<void> {
  const stops: string[] = [];
  for (let i = 0; i < 25; i++) {
    await page.keyboard.press(onMacWebkit() ? "Alt+Tab" : "Tab");
    const { name } = await focusState(page);
    stops.push(name);
    if (!name.startsWith("body")) {
      // WebKit scrolls to the focused control a moment after the focus moved.
      await expect.poll(() => focusState(page), `the focus shows on: ${stops.join(" → ")}`).toEqual({ name, ring: true, visible: true });
    }
    if (await target.evaluate((el) => el === document.activeElement)) return;
  }
  throw new Error(`Tab never reached the element; it stopped at: ${stops.join(" → ")}`);
}

/**
 * Whether tabTo's key stops on links. On Linux and Windows, WebKit's Tab skips them, as Safari's does until its user
 * turns on "Press Tab to highlight each item on a webpage", a setting this build of it doesn't have.
 */
const tabsToLinks = () => test.info().project.name !== "webkit" || onMacWebkit();

/**
 * What sticks out of the screen sideways: the page itself, a part of the sheet that clips or scrolls its own
 * content (a round's sheet is fixed, so it never makes the page wider), and any text, field or button whose box
 * crosses the screen's edge. Empty when nothing is cut off. What only a screen reader sees is left out.
 */
const cutOff = (page: Page) =>
  page.evaluate(() => {
    const width = document.documentElement.clientWidth;
    const out: string[] = [];
    const name = (el: Element) => `${el.tagName.toLowerCase()}.${el.className} ${(el.textContent ?? "").slice(0, 30)}`;
    if (document.documentElement.scrollWidth > width) out.push(`the page is ${document.documentElement.scrollWidth} px wide`);
    for (const el of document.querySelectorAll("main, main *")) {
      if (el.closest(".sr-only") || el.closest("svg")) continue;
      const box = el.getBoundingClientRect();
      if (box.width === 0) continue;
      if (box.left < -0.5 || box.right > width + 0.5) out.push(`${name(el)}: ${Math.round(box.left)} to ${Math.round(box.right)}`);
      const clips = getComputedStyle(el).overflowX !== "visible" && !el.matches("input");
      if (clips && el.scrollWidth > el.clientWidth) out.push(`${name(el)}: ${el.scrollWidth} px in ${el.clientWidth}`);
    }
    return out;
  });

test("the accessibility statement opens from the home screen, passes axe, and leads back", async ({ page }) => {
  await openHome(page);
  await page.getByRole("link", { name: "הצהרת נגישות" }).click();
  const heading = page.getByRole("heading", { level: 1, name: "הצהרת נגישות" });
  await expect(heading).toBeVisible();
  await expect(page).toHaveURL(/\/#accessibility$/);
  await expect.poll(() => focused(page), "the page's heading takes focus").toBe("h1 הצהרת נגישות");
  for (const name of ["לפי מה עובדים", "מה נעשה", "מה עוד לא מושלם", "נתקלתם בבעיה?"]) {
    await expect(page.getByRole("heading", { level: 2, name })).toBeVisible();
  }
  await expect(page.locator('a[href^="mailto:"]')).toBeVisible();
  expect(await checkA11y(page, "accessibility statement", heading)).toBe("checked");

  await page.getByRole("link", { name: "חזרה למשחק" }).click();
  await expect(page.getByRole("heading", { level: 1, name: /טיק טאק אות/ })).toBeVisible();
  await expect(page).toHaveURL(/\/$/);
  await loadPage(page, "/#accessibility");
  await expect(heading).toBeVisible();
});

test("a game is played from the keyboard alone, and the focus always shows", async ({ host, guest }) => {
  const page = host.page;
  await openHome(page);
  // From the top of the page: the two links, then the nickname, then the room.
  if (tabsToLinks()) {
    await tabTo(page, page.getByRole("link", { name: "פרטיות ותנאי שימוש" }));
    await tabTo(page, page.getByRole("link", { name: "הצהרת נגישות" }));
  }
  await tabTo(page, page.getByLabel("הכינוי שלכם"));
  await page.keyboard.type(host.nickname);
  await tabTo(page, page.getByRole("button", { name: /^פתיחת חדר/ }));
  await page.keyboard.press("Enter");

  await joinRoom(guest, await roomCode(page));
  const start = page.getByRole("button", { name: "התחלת המשחק" });
  await expect(start).toBeEnabled();
  await tabTo(page, start);
  await page.keyboard.press("Enter");

  // The answer field has the focus by itself: type and press Enter.
  const view = await readRound(page);
  await expect(answerField(page)).toBeFocused();
  const [word] = validAnswers(view.category, view.letter, 1);
  await page.keyboard.type(word!);
  await page.keyboard.press("Enter");
  await expect(page.getByRole("group", { name: "התשובה שלכם" }).locator(".locked-answer")).toHaveText(word!);
  await answerField(guest.page).fill(unknownAnswer(view.letter));
  await answerField(guest.page).press("Enter");

  const accept = page.getByRole("button", { name: "מקבלים" });
  await expect(accept).toBeVisible({ timeout: PHASE_TIMEOUT });
  await tabTo(page, accept);
  await page.keyboard.press("Enter");
  await expect(page.getByRole("heading", { level: 1, name: "תוצאות סיבוב 1" })).toBeVisible({ timeout: PHASE_TIMEOUT });
  await expect(page.getByText("התקבל בהצבעה · 1 בעד, 0 נגד")).toBeVisible();

  // Leaving asks first: Escape keeps the seat.
  await tabTo(page, page.getByRole("button", { name: "יציאה מהמשחק" }));
  await page.keyboard.press("Enter");
  await expect(page.getByRole("dialog")).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(page.getByRole("dialog")).toBeHidden();
});

test.describe("zoomed in", () => {
  // The page reflows to a zoom on a computer; a touchscreen's pinch magnifies it as it is.
  test.use({ hasTouch: false, isMobile: false });

  test("at a 400% zoom nothing is cut off at the sides, and the focused control isn't hidden", async ({ host, guest }) => {
    await playZoomedIn(host, guest);
  });
});

async function playZoomedIn(host: Player, guest: Player): Promise<void> {
  const page = host.page;
  await page.setViewportSize(ZOOMED);
  for (const [path, title] of [
    ["/#privacy", "פרטיות ותנאי שימוש"],
    ["/#accessibility", "הצהרת נגישות"],
  ] as const) {
    await loadPage(page, path);
    await expect(page.getByRole("heading", { level: 1, name: title })).toBeVisible();
    expect(await cutOff(page), path).toEqual([]);
    if (tabsToLinks()) await tabTo(page, page.getByRole("link", { name: "חזרה למשחק" }));
  }

  await openHome(page);
  expect(await cutOff(page), "home").toEqual([]);
  await tabTo(page, page.getByLabel("הכינוי שלכם"));
  await page.keyboard.type(host.nickname);
  await tabTo(page, page.getByRole("button", { name: /^פתיחת חדר/ }));
  await page.keyboard.press("Enter");
  await joinRoom(guest, await roomCode(page));
  const start = page.getByRole("button", { name: "התחלת המשחק" });
  await expect(start).toBeEnabled();
  expect(await cutOff(page), "lobby").toEqual([]);
  await tabTo(page, start);
  await page.keyboard.press("Enter");

  const view = await readRound(page);
  expect(await cutOff(page), "round").toEqual([]);
  await expect(answerField(page)).toBeFocused();
  await expect.poll(async () => (await focusState(page)).visible, "the answer field is in view").toBe(true);
  await answerField(guest.page).fill(unknownAnswer(view.letter));
  await answerField(guest.page).press("Enter");
  const accept = page.getByRole("button", { name: "מקבלים" });
  await expect(accept).toBeVisible({ timeout: PHASE_TIMEOUT });
  expect(await cutOff(page), "vote").toEqual([]);
  await tabTo(page, accept);
  await page.keyboard.press("Enter");
  await expect(page.getByRole("heading", { level: 1, name: "תוצאות סיבוב 1" })).toBeVisible({ timeout: PHASE_TIMEOUT });
  expect(await cutOff(page), "results").toEqual([]);
  await expect(page.getByRole("heading", { level: 1, name: "המשחק נגמר" })).toBeVisible({ timeout: PHASE_TIMEOUT });
  expect(await cutOff(page), "final ranking").toEqual([]);
}
