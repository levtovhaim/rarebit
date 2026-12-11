// The home page with the phone's own keyboard up. A nickname and a room code take Latin letters and digits, so
// the home keeps the phone's keyboard (the game's own keys type Hebrew answers only, ADR 0145). While that
// keyboard is up, the field being typed in and the buttons after it stay in view above it, in order, none over
// another, and how a game goes steps aside until it closes. A test browser has no on-screen keyboard, so each
// test makes the visible part shorter the way a phone does when its keyboard opens: Android's browsers shrink
// the page (interactive-widget=resizes-content in index.html), iOS Safari keeps the page's height and shrinks
// only the visual viewport. Without a touchscreen (Firefox here: it has no touch emulation) the home stays as
// it is. Enter in the nickname field takes the next step: it joins when a join link brought a room code. The
// room code takes English letters and digits only: a Hebrew keyboard's letters don't get in, and the line above
// the field says so.
import type { Page } from "@playwright/test";
import { checkA11y } from "../support/axe";
import { createRoom, expect, openHome, test } from "../support/game";

/** Two phone screens, 375 px wide, and the keyboard each one opens (with its suggestion bar). */
const PHONES = [
  { height: 812, keyboard: 336 },
  { height: 667, keyboard: 260 },
];

/** How a phone's browser makes room for its keyboard. */
type Way = "android" | "ios";

async function openKeyboard(page: Page, way: Way, height: number, keyboard: number): Promise<void> {
  if (way === "android") {
    await page.setViewportSize({ width: 375, height: height - keyboard });
    return;
  }
  await page.evaluate((visible) => {
    const vv = window.visualViewport!;
    Object.defineProperty(vv, "height", { configurable: true, get: () => visible });
    vv.dispatchEvent(new Event("resize"));
  }, height - keyboard);
}

async function closeKeyboard(page: Page, way: Way, height: number): Promise<void> {
  if (way === "android") {
    await page.setViewportSize({ width: 375, height });
    return;
  }
  await page.evaluate(() => {
    const vv = window.visualViewport!;
    delete (vv as unknown as { height?: number }).height;
    vv.dispatchEvent(new Event("resize"));
  });
}

interface Box {
  top: number;
  bottom: number;
}

/** The visible part of the page, and where each part of the home is, in one step. */
async function snap(page: Page): Promise<{ visible: Box; parts: Record<string, Box> }> {
  return page.evaluate(() => {
    const vv = window.visualViewport!;
    const box = (el: Element | null | undefined): Box => {
      const r = el!.getBoundingClientRect();
      return { top: r.top, bottom: r.bottom };
    };
    const buttons = [...document.querySelectorAll(".thumb button")];
    return {
      visible: { top: vv.offsetTop, bottom: vv.offsetTop + vv.height },
      parts: {
        nickname: box(document.querySelector("#nickname")),
        create: box(buttons[0]),
        quickplay: box(buttons[1]),
        note: box(document.querySelector("#code-note")),
        code: box(document.querySelector("#code")),
        join: box(buttons[2]),
      },
    };
  });
}

/** Every part inside the visible part, and each one below the one before it, none over another. */
function expectInViewInOrder(s: { visible: Box; parts: Record<string, Box> }, where: string): void {
  for (const [name, b] of Object.entries(s.parts)) {
    expect(b.top, `${where}: the ${name} top is in view`).toBeGreaterThanOrEqual(s.visible.top - 0.5);
    expect(b.bottom, `${where}: the ${name} bottom is in view`).toBeLessThanOrEqual(s.visible.bottom + 0.5);
  }
  // The code field and its join button share a line; the rest come one under another.
  const pairs: Array<[string, string]> = [
    ["nickname", "create"],
    ["create", "quickplay"],
    ["quickplay", "note"],
    ["note", "code"],
  ];
  for (const [above, below] of pairs) {
    expect(s.parts[above]!.bottom, `${where}: ${above} ends before ${below} starts`).toBeLessThanOrEqual(s.parts[below]!.top + 0.5);
  }
}

for (const way of ["android", "ios"] as const) {
  test(`with the keyboard up (${way}), the field and the buttons after it stay in view`, async ({ page }) => {
    const touch = !!test.info().project.use.hasTouch;
    const howTo = page.getByRole("heading", { level: 2, name: "איך משחקים" });
    const nickname = page.getByLabel("הכינוי שלכם");
    for (const { height, keyboard } of PHONES) {
      const where = `375×${height}, keyboard ${keyboard} px`;
      await page.setViewportSize({ width: 375, height });
      await openHome(page);
      await expect(howTo).toBeVisible();
      if (touch) await nickname.tap();
      else await nickname.click();
      await nickname.pressSequentially("נועה");
      await openKeyboard(page, way, height, keyboard);
      if (!touch) {
        // No touchscreen, no phone keyboard: the home doesn't change.
        await expect(howTo).toBeVisible();
        continue;
      }
      await expect(howTo).toBeHidden();
      await expect(page.getByText("ארץ עיר לטלפון. התשובה הנדירה מנצחת.")).toBeHidden();
      await expect(nickname).toBeFocused();
      expectInViewInOrder(await snap(page), `${where}, nickname`);
      if (height === 812) expect(await checkA11y(page, `home with the keyboard up (${way})`, nickname)).toBe("checked");

      // The keyboard closes: the whole home again, how to play included.
      await closeKeyboard(page, way, height);
      await expect(howTo).toBeVisible();

      // The room code's field, the same.
      const code = page.getByLabel("קוד חדר");
      await code.tap();
      await code.pressSequentially("abc234");
      await openKeyboard(page, way, height, keyboard);
      await expect(howTo).toBeHidden();
      await expect(code).toBeFocused();
      await expect(code).toHaveValue("ABC234");
      expectInViewInOrder(await snap(page), `${where}, room code`);
      await closeKeyboard(page, way, height);
      await expect(howTo).toBeVisible();
    }
  });
}

test("Enter in the nickname field takes the next step", async ({ host, guest }) => {
  const touch = !!test.info().project.use.hasTouch;
  // No room code: the choice comes next. A touchscreen closes the keyboard to show it; a keyboard stays.
  await openHome(guest.page);
  const nickname = guest.page.getByLabel("הכינוי שלכם");
  await expect(nickname).toHaveAttribute("enterkeyhint", "done");
  await nickname.fill(guest.nickname);
  await nickname.press("Enter");
  if (touch) await expect(nickname).not.toBeFocused();
  else await expect(nickname).toBeFocused();

  // A join link brought the code: Enter joins.
  const code = await createRoom(host);
  await openHome(guest.page, `/?room=${code}`);
  await expect(nickname).toHaveAttribute("enterkeyhint", "go");
  await nickname.fill(guest.nickname);
  await nickname.press("Enter");
  await expect(guest.page.getByRole("heading", { name: "שחקנים · 2 מתוך 8" })).toBeVisible();
});

test("the nickname field reads a Latin nickname left to right", async ({ page }) => {
  await openHome(page);
  const nickname = page.getByLabel("הכינוי שלכם");
  await expect(nickname).not.toHaveAttribute("dir", /.*/);
  await nickname.fill("Noa");
  await expect(nickname).toHaveAttribute("dir", "auto");
  expect(await nickname.evaluate((el) => getComputedStyle(el).direction)).toBe("ltr");
  await nickname.fill("נועה");
  expect(await nickname.evaluate((el) => getComputedStyle(el).direction)).toBe("rtl");
});

test("the room code takes English letters and digits only, and says so", async ({ page }) => {
  const touch = !!test.info().project.use.hasTouch;
  await page.setViewportSize({ width: 375, height: 667 });
  await openHome(page);
  const code = page.getByLabel("קוד חדר");
  const note = page.locator("#code-note");
  await expect(note).toHaveText("יש לכם קוד?");
  if (touch) await code.tap();
  else await code.click();

  // A Hebrew keyboard: its letters don't get in, and the line above the field says what does.
  await code.pressSequentially("שנב");
  await expect(code).toHaveValue("");
  await expect(note).toHaveText("הקוד באנגלית ובספרות");
  await expect(code).toHaveAttribute("aria-invalid", "true");
  await expect(code).toHaveAttribute("aria-describedby", "code-note");
  if (touch) {
    // On the smallest phone with its keyboard up, the note is in view, right above the field.
    await openKeyboard(page, "android", 667, 260);
    await expect(page.getByRole("heading", { level: 2, name: "איך משחקים" })).toBeHidden();
    await expect(code).toBeFocused();
    expectInViewInOrder(await snap(page), "375×667, keyboard 260 px, the code's note");
  }
  expect(await checkA11y(page, "home with the room code's note", code)).toBe("checked");

  // English keys again: in they go, and the note gives its line back.
  await code.pressSequentially("abc234");
  await expect(code).toHaveValue("ABC234");
  await expect(note).toHaveText("יש לכם קוד?");
  await expect(code).toHaveAttribute("aria-invalid", "false");
  await expect(code).not.toHaveAttribute("aria-describedby");
});
