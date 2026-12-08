// A private room: the host opens it, the code reads left to right, a second player joins by typing it.
import { createRoom, expect, joinRoom, lineOf, openHome, test } from "../support/game";

test("the host opens a room and a guest joins by its code", async ({ host, guest }) => {
  const code = await createRoom(host);
  const hostPage = host.page;

  // The code's boxes run left to right inside the right-to-left page: first character leftmost.
  const boxes = hostPage.locator(".code > span");
  await expect(boxes).toHaveText(code.split(""));
  expect(await hostPage.locator(".code").evaluate((el) => getComputedStyle(el).direction)).toBe("ltr");
  const first = await boxes.first().boundingBox();
  const last = await boxes.last().boundingBox();
  expect(first && last && first.x < last.x, "the first character is left of the last").toBe(true);

  await expect(hostPage.getByRole("heading", { name: "שחקנים · 1 מתוך 8" })).toBeVisible();
  await expect(hostPage.getByRole("button", { name: "צריך לפחות שני שחקנים" })).toBeDisabled();

  await joinRoom(guest, code);

  // Both see both players; the host is marked, and only the host can start.
  for (const p of [host, guest]) {
    await expect(p.page.getByRole("heading", { name: "שחקנים · 2 מתוך 8" })).toBeVisible();
    const players = p.page.locator("ul.players > li");
    await expect(players).toHaveCount(2);
    await expect(lineOf(players, host.nickname)).toContainText("פתח/ה את החדר");
    await expect(lineOf(players, p.nickname)).toContainText("את/ה");
  }
  await expect(hostPage.getByRole("button", { name: "התחלת המשחק" })).toBeEnabled();
  await expect(guest.page.getByText("מחכים שמי שפתח את החדר יתחיל")).toBeVisible();
  await expect(guest.page.getByRole("button", { name: "התחלת המשחק" })).toHaveCount(0);
});

test("the tab's title leads with the room code while in the room", async ({ host }) => {
  await openHome(host.page);
  const title = await host.page.title();
  expect(title).toContain("טיק טאק אות");

  const code = await createRoom(host);
  await expect(host.page).toHaveTitle(`${code} · ${title}`);

  // Leaving the room puts the page's own title back.
  await host.page.getByRole("button", { name: "יציאה מהחדר" }).click();
  await expect(host.page.getByRole("button", { name: /^פתיחת חדר/ })).toBeVisible();
  await expect(host.page).toHaveTitle(title);
});
