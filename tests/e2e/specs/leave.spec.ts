// Leaving a game in progress (ADR 0131): a quiet "יציאה" in the top line of every game screen asks first,
// with staying as the default. Leaving gives the seat up for good: the page goes home, and a reload stays
// there. The others play on, and the final ranking shows the one who left after everyone who stayed, tagged,
// with their points. Alone against bots, leaving ends the game, and the old seat can't come back.
import { checkA11y } from "../support/axe";
import { exclusive } from "../support/exclusive";
import { answer, expect, lineOf, openHome, PHASE_TIMEOUT, readRound, seat, startGame, test } from "../support/game";
import { validAnswers } from "../support/words";

const LEAVE = "יציאה מהמשחק";
const ASK = "לצאת מהמשחק?";
const STAY = "להמשיך לשחק";
const YES = "כן, לצאת";

test("a player leaves mid-game; the other plays on to the final ranking, with the leaver ranked last", async ({ host, guest }) => {
  await startGame(host, guest);
  const view = await readRound(guest.page);
  const [hostWord] = validAnswers(view.category, view.letter, 1);
  await answer(host.page, hostWord!);
  const before = await seat(guest.page);

  // The way out, in the top line; a stray tap only asks, and staying has the focus.
  const page = guest.page;
  await page.getByRole("button", { name: LEAVE }).click();
  const dialog = page.getByRole("dialog", { name: ASK });
  await expect(dialog).toBeVisible();
  await expect(dialog).toContainText("לא תוכלו לחזור למשחק הזה");
  await expect(dialog.getByRole("button", { name: STAY })).toBeFocused();
  expect(await checkA11y(page, "leave confirmation", dialog)).toBe("checked");
  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
  expect((await seat(page)).playerId, "Escape keeps the seat").toBe(before.playerId);

  // This time, leave.
  await page.getByRole("button", { name: LEAVE }).click();
  await dialog.getByRole("button", { name: YES }).click();
  await expect(page.getByRole("button", { name: /^פתיחת חדר/ })).toBeVisible();
  expect(await page.evaluate(() => localStorage.getItem("rarebit.seat")), "the seat is forgotten").toBeNull();
  await page.reload();
  await expect(page.getByRole("button", { name: /^פתיחת חדר/ })).toBeEnabled(); // home again, not the game

  // The host plays on to the end: alone, the game ends after the round. The leaver ranks last, tagged.
  const end = host.page.getByRole("heading", { level: 1, name: "המשחק נגמר" });
  await expect(end).toBeVisible({ timeout: 2 * PHASE_TIMEOUT });
  await expect(host.page.locator(".winner")).toContainText(host.nickname);
  const rows = host.page.locator("ul.players > li");
  await expect(rows).toHaveCount(2);
  await expect(rows.last()).toContainText(guest.nickname);
  await expect(lineOf(rows, guest.nickname).locator(".tag")).toHaveText("יצא/ה");
});

test("alone against bots, leaving ends the game, and the old seat can't come back", async ({ host, baseURL }) => {
  const page = host.page;
  await openHome(page);
  await page.getByLabel("הכינוי שלכם").fill(host.nickname);
  let alone = false;
  await exclusive("quickplay", baseURL ?? "", async () => {
    await page.getByRole("button", { name: /^משחק מהיר/ }).click();
    const playBots = page.getByRole("button", { name: /^שחקו נגד בוטים/ });
    await expect(playBots).toBeEnabled();
    // Quick play can seat someone else here (a player of an earlier run, gone but still seated).
    alone = (await page.locator("ul.players > li").count()) === 1;
    await playBots.click();
    await expect(page.getByText(/^סיבוב 1 מתוך \d+$/)).toBeVisible({ timeout: PHASE_TIMEOUT });
  });
  const saved = await page.evaluate(() => localStorage.getItem("rarebit.seat"));

  await page.getByRole("button", { name: LEAVE }).click();
  const dialog = page.getByRole("dialog", { name: ASK });
  await expect(dialog).toBeVisible();
  if (alone) await expect(dialog).toContainText("אין במשחק אנשים נוספים, אז הוא ייגמר כשתצאו.");
  else test.info().annotations.push({ type: "someone else was seated", description: "the game goes on without this player" });
  await dialog.getByRole("button", { name: YES }).click();
  await expect(page.getByRole("button", { name: /^פתיחת חדר/ })).toBeVisible();
  expect(await page.evaluate(() => localStorage.getItem("rarebit.seat"))).toBeNull();

  // The seat given up can't be resumed: with it put back, a reload can't get into the room.
  await page.evaluate((s) => localStorage.setItem("rarebit.seat", s!), saved);
  await page.reload();
  await expect(page.getByRole("heading", { name: "אי אפשר לחזור לחדר" })).toBeVisible({ timeout: PHASE_TIMEOUT });
});
