// The home page: Hebrew, right to left, with the parts that must stay left to right (the room code, the
// Latin wordmark), the checks a player meets before any room exists, and the privacy and terms page.
import { checkA11y, focused } from "../support/axe";
import { expect, loadPage, openHome, test } from "../support/game";

test("the page is Hebrew and right to left", async ({ page }) => {
  await openHome(page);
  const html = page.locator("html");
  await expect(html).toHaveAttribute("lang", "he");
  await expect(html).toHaveAttribute("dir", "rtl");
  await expect(page.getByRole("heading", { level: 1, name: /טיק טאק אות/ })).toBeVisible();
  await expect(page.getByText("ארץ עיר לטלפון. התשובה הנדירה מנצחת.")).toBeVisible();
  // Latin text inside the Hebrew page keeps its own direction.
  await expect(page.getByText("tiktakot", { exact: true })).toHaveAttribute("dir", "ltr");
  await expect(page.getByLabel("קוד חדר")).toHaveAttribute("dir", "ltr");
  // How to play, in a few short lines.
  await expect(page.getByRole("heading", { level: 2, name: "איך משחקים" })).toBeVisible();
  await expect(page.getByRole("listitem")).toHaveCount(4);
});

test("the name stays on one line, inside the page, on narrow phones", async ({ page }) => {
  for (const width of [320, 375, 414]) {
    await page.setViewportSize({ width, height: 800 });
    await openHome(page);
    const fit = await page.evaluate(async () => {
      await document.fonts.ready;
      const heading = document.querySelector("h1")!;
      const name = [...heading.childNodes].find((n) => n.nodeType === Node.TEXT_NODE && n.textContent!.trim() !== "")!;
      const range = document.createRange();
      range.selectNodeContents(name);
      const text = range.getBoundingClientRect();
      const column = heading.getBoundingClientRect();
      return { lines: range.getClientRects().length, inside: text.left >= column.left - 0.5 && text.right <= column.right + 0.5 };
    });
    expect(fit, `${width} px wide`).toEqual({ lines: 1, inside: true });
  }
});

test("the nickname field is in view when the home opens, not under the buttons", async ({ page }) => {
  // An iPhone with its browser's bars, and a small phone.
  for (const viewport of [
    { width: 393, height: 659 },
    { width: 320, height: 568 },
  ]) {
    await page.setViewportSize(viewport);
    await openHome(page);
    const nickname = page.getByLabel("הכינוי שלכם");
    await expect(nickname).toBeInViewport({ ratio: 1 });
    const onTop = await nickname.evaluate((el) => {
      const box = el.getBoundingClientRect();
      return [box.top + 4, box.bottom - 4].every((y) => document.elementFromPoint(box.left + box.width / 2, y) === el);
    });
    expect(onTop, `nothing over the field at ${viewport.width} by ${viewport.height}`).toBe(true);
  }
});

test("a nickname that breaks the rule is explained, not sent", async ({ page }) => {
  await openHome(page);
  const nickname = page.getByLabel("הכינוי שלכם");
  await nickname.fill("x");
  await page.getByRole("button", { name: /^פתיחת חדר/ }).click();
  await expect(page.getByText("כינוי צריך 2–16 אותיות בעברית או באנגלית, ספרות או רווחים.")).toBeVisible();
  await expect(nickname).toHaveAttribute("aria-invalid", "true");
  await expect(page.getByRole("heading", { level: 1, name: /טיק טאק אות/ })).toBeVisible();
});

test("the room code is typed in capitals, and a join link fills it in", async ({ page }) => {
  await openHome(page);
  const code = page.getByLabel("קוד חדר");
  const join = page.getByRole("button", { name: "הצטרפות" });
  await code.fill("abc23");
  await expect(code).toHaveValue("ABC23");
  await expect(join).toBeDisabled();
  await code.fill("abc234");
  await expect(join).toBeEnabled();

  await openHome(page, "/?room=XYZ789");
  await expect(page.getByLabel("קוד חדר")).toHaveValue("XYZ789");
  // The address is cleaned once the code is read, so a reload doesn't fill it in again.
  await expect(page).toHaveURL(/\/$/);
});

test("a code no room has is refused in words", async ({ page }) => {
  await openHome(page);
  await page.getByLabel("הכינוי שלכם").fill("רוני");
  // Room codes are random: a fresh one is free unless this exact code was made in the last minutes.
  await page.getByLabel("קוד חדר").fill("ZZZZ22");
  await page.getByRole("button", { name: "הצטרפות" }).click();
  await expect(page.getByRole("alert")).toHaveText("אין חדר עם הקוד הזה. בדקו את הקוד ונסו שוב.");
});

test("the privacy and terms page opens from the home screen, passes axe, and leads back", async ({ page }) => {
  await openHome(page);
  await page.getByRole("link", { name: "פרטיות ותנאי שימוש" }).click();
  const heading = page.getByRole("heading", { level: 1, name: "פרטיות ותנאי שימוש" });
  await expect(heading).toBeVisible();
  await expect(page).toHaveURL(/\/#privacy$/);
  await expect.poll(() => focused(page), "the page's heading takes focus").toBe("h1 פרטיות ותנאי שימוש");
  for (const name of [
    "מי מפעיל את האתר, ולמה נשמר מידע",
    "מה נשמר בשרת",
    "כתובת IP ויומנים",
    "מה נשמר בטלפון שלכם",
    "מה לא קורה",
    "הזכויות שלכם",
    "ילדים",
    "תנאי שימוש",
    "יצירת קשר",
  ]) {
    await expect(page.getByRole("heading", { level: 2, name })).toBeVisible();
  }
  expect(await checkA11y(page, "privacy and terms", heading)).toBe("checked");

  await page.getByRole("link", { name: "חזרה למשחק" }).click();
  const home = page.getByRole("heading", { level: 1, name: /טיק טאק אות/ });
  await expect(home).toBeVisible();
  await expect.poll(() => focused(page), "back home, the home heading takes focus").toMatch(/^h1 טיק טאק אות/);
  // The address is left clean, without the fragment.
  await expect(page).toHaveURL(/\/$/);
  // The browser's back button opens the page again.
  await page.goBack();
  await expect(heading).toBeVisible();

  // A link straight to the page opens it, with the game's connection up underneath.
  await loadPage(page, "/#privacy");
  await expect(heading).toBeVisible();
});
