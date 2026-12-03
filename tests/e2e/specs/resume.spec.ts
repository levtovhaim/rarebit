// A reload mid-round: the page reads its seat from localStorage, resumes it, and the answer sent before
// the reload is still the player's. Nothing new joins the room.
import { answer, expect, lineOf, readRound, resultLines, seat, startGame, test } from "../support/game";
import { validAnswers } from "../support/words";

test("a reload mid-round resumes the same seat", async ({ host, guest }) => {
  await startGame(host, guest);
  const view = await readRound(guest.page);
  const [hostWord, guestWord] = validAnswers(view.category, view.letter, 2);
  await Promise.all([answer(host.page, hostWord!), answer(guest.page, guestWord!)]);
  const before = await seat(guest.page);

  await guest.page.reload();

  // Back in the same room, at the same round: its screen, or its results if the round ended meanwhile.
  await expect(guest.page.getByText(new RegExp(`^סיבוב ${view.round} מתוך \\d+$`))).toBeVisible();
  const after = await seat(guest.page);
  expect(after.roomCode).toBe(before.roomCode);
  expect(after.playerId).toBe(before.playerId);

  // The round's results count two players, and the guest's answer from before the reload is theirs.
  const lines = await resultLines(guest.page, view.round);
  await expect(lines).toHaveCount(2);
  const mine = lineOf(lines, guest.nickname);
  await expect(mine.locator(".answer")).toHaveText(guestWord!);
  await expect(mine.locator(".verdict")).toHaveText("✓ נכון");
});
