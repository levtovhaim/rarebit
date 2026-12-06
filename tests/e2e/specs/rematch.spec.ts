// A new game with the same players (ADR 0123): from the final ranking, the first player to ask opens a new
// private room and hosts it; the other sees who is already waiting there and joins with one tap, without
// typing a code. The new host starts it with both.
import { expect, lineOf, PHASE_TIMEOUT, roomCode, seat, startGame, test } from "../support/game";

test("both players go from the final ranking into a new game together", async ({ host, guest }) => {
  await startGame(host, guest);
  const ended = await seat(host.page);
  // No answers needed: the rounds end on time, and the game with them.
  for (const p of [host, guest]) {
    await expect(p.page.getByRole("heading", { name: "המשחק נגמר" })).toBeVisible({ timeout: 2 * PHASE_TIMEOUT });
    await expect(p.page.getByText("חדר חדש לשחקנים מהמשחק הזה, בלי להקליד קוד")).toBeVisible();
  }

  // The guest asks first: a new private room, with the guest in it as its host.
  await guest.page.getByRole("button", { name: "משחק חוזר עם אותם שחקנים" }).click();
  const code = await roomCode(guest.page);
  expect(code, "a new room, not the one that ended").not.toBe(ended.roomCode);
  await expect(guest.page.getByRole("heading", { name: "שחקנים · 1 מתוך 8" })).toBeVisible();

  // The host, still on the final ranking, sees who is waiting there, and joins with one tap.
  await expect(host.page.getByText(`כבר מחכים שם: ${guest.nickname}`)).toBeVisible();
  await expect(lineOf(host.page.locator("ul.players > li"), guest.nickname)).toContainText("במשחק החוזר");
  await host.page.getByRole("button", { name: "להצטרף למשחק החוזר" }).click();
  expect(await roomCode(host.page)).toBe(code);
  for (const p of [host, guest]) {
    await expect(p.page.getByRole("heading", { name: "שחקנים · 2 מתוך 8" })).toBeVisible();
    await expect(lineOf(p.page.locator("ul.players > li"), guest.nickname)).toContainText("פתח/ה את החדר");
  }
  // A reload now goes back to the new room.
  expect((await seat(host.page)).roomCode).toBe(code);

  // The one who asked first starts it, with both.
  await expect(host.page.getByText("מחכים שמי שפתח את החדר יתחיל")).toBeVisible();
  await guest.page.getByRole("button", { name: "התחלת המשחק" }).click();
  for (const p of [host, guest]) {
    await expect(p.page.getByText(/^סיבוב 1 מתוך \d+$/)).toBeVisible({ timeout: PHASE_TIMEOUT });
  }
});
