// The home page: Hebrew, right to left, with the parts that must stay left to right (the room code, the
// Latin wordmark), and the checks a player meets before any room exists.
import { expect, openHome, test } from "../support/game";

test("the page is Hebrew and right to left", async ({ page }) => {
  await openHome(page);
  const html = page.locator("html");
  await expect(html).toHaveAttribute("lang", "he");
  await expect(html).toHaveAttribute("dir", "rtl");
  await expect(page.getByRole("heading", { level: 1, name: /טיק-טק-אות/ })).toBeVisible();
  await expect(page.getByText("ארץ עיר לטלפון. התשובה הנדירה מנצחת.")).toBeVisible();
  // Latin text inside the Hebrew page keeps its own direction.
  await expect(page.getByText("TikTakOt", { exact: true })).toHaveAttribute("dir", "ltr");
  await expect(page.getByLabel("קוד חדר")).toHaveAttribute("dir", "ltr");
});

test("a nickname that breaks the rule is explained, not sent", async ({ page }) => {
  await openHome(page);
  const nickname = page.getByLabel("הכינוי שלכם");
  await nickname.fill("x");
  await page.getByRole("button", { name: /^פתיחת חדר/ }).click();
  await expect(page.getByText("כינוי צריך 2–16 אותיות בעברית או באנגלית, ספרות או רווחים.")).toBeVisible();
  await expect(nickname).toHaveAttribute("aria-invalid", "true");
  await expect(page.getByRole("heading", { level: 1, name: /טיק-טק-אות/ })).toBeVisible();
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
