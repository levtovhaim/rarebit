// Mute and report another player (ADR 0134). The ⋯ on another person's line opens their actions. Mute
// hides the player's nickname and written answers in this browser only, for the rest of the room, and a
// reload keeps it; the muted player's own view doesn't change. A report goes to the game once, and the
// button then says so.
import { checkA11y } from "../support/axe";
import { answer, createRoom, expect, joinRoom, lineOf, readRound, resultLines, test } from "../support/game";
import { validAnswers } from "../support/words";

const MUTED = "שחקן/ית מושתק/ת";

test("a player mutes and reports another: hidden in their own view only, kept across a reload, reported once", async ({ host, guest }) => {
  const code = await createRoom(host);
  await joinRoom(guest, code);
  const page = host.page;
  const players = page.locator("ul.players");

  // Only the other person's line has the control.
  await expect(page.getByRole("button", { name: /^השתקה או דיווח: / })).toHaveCount(1);
  await expect(guest.page.getByRole("button", { name: /^השתקה או דיווח: / })).toHaveCount(1);
  await page.getByRole("button", { name: `השתקה או דיווח: ${guest.nickname}` }).click();
  const dialog = page.getByRole("dialog");
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole("heading", { name: guest.nickname })).toBeVisible();
  // Mute first, with the focus: a stray Enter does only what the same button undoes.
  await expect(dialog.getByRole("button", { name: "השתקה" })).toBeFocused();
  expect(await checkA11y(page, "player actions", dialog)).toBe("checked");

  await dialog.getByRole("button", { name: "השתקה" }).click();
  await expect(dialog.getByRole("button", { name: "ביטול השתקה" })).toBeVisible();
  await dialog.getByRole("button", { name: "דיווח" }).click();
  await expect(dialog.getByRole("button", { name: "דיווחתם" })).toBeDisabled();
  await expect(dialog.getByRole("button", { name: "סגירה" })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();

  // Hidden here, by name and in the control's own label; unchanged on the muted player's phone.
  await expect(players.getByText(guest.nickname, { exact: true })).toHaveCount(0);
  await expect(players.getByText(MUTED)).toBeVisible();
  await expect(page.getByRole("button", { name: `השתקה או דיווח: ${MUTED}` })).toBeVisible();
  await expect(guest.page.locator("ul.players").getByText(guest.nickname, { exact: true })).toBeVisible();

  // A reload in the middle of the room keeps both: the page comes back muted, the report remembered.
  await page.reload();
  await expect(players.getByText(MUTED)).toBeVisible();
  await page.getByRole("button", { name: `השתקה או דיווח: ${MUTED}` }).click();
  await expect(page.getByRole("dialog").getByRole("button", { name: "דיווחתם" })).toBeDisabled();
  await page.getByRole("dialog").getByRole("button", { name: "סגירה" }).click();
  await expect(page.getByRole("dialog")).toBeHidden();

  // In the round's results the muted player's answer is hidden too; their own results show it.
  await page.getByRole("button", { name: "התחלת המשחק" }).click();
  const view = await readRound(guest.page);
  const [word] = validAnswers(view.category, view.letter, 1);
  await answer(guest.page, word!);
  const muted = lineOf(await resultLines(page, 1), MUTED);
  await expect(muted).toContainText("מוסתר");
  await expect(muted).not.toContainText(word!);
  await expect(lineOf(await resultLines(guest.page, 1), guest.nickname)).toContainText(word!);
});
