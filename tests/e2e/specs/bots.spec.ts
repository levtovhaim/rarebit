// Quick play against bots (ADR 0127): one player in quick play presses "שחקו נגד בוטים"; bots take the free
// seats and the game starts at once. Every bot is tagged "בוט" in the results and the final ranking, and the
// player plays every round to the end.
//
// The browsers run this side by side against one game, and quick play seats everyone in its one open room. So
// joining and bringing the bots in is one step at a time across them (support/exclusive.ts): the bots take
// the room out of matchmaking, and the next browser gets a room of its own. The checks still allow for
// someone else at the table (a player of an earlier run, gone but still seated): at least one bot, never an
// exact count of people.
import { checkA11y } from "../support/axe";
import { exclusive } from "../support/exclusive";
import { answer, expect, openHome, PHASE_TIMEOUT, readRound, resultLines, test } from "../support/game";
import { validAnswers } from "../support/words";

/** The tag beside a bot's name, and nothing else. */
const BOT = /^בוט$/;

test("one player brings in bots and plays them to the final ranking", async ({ host, baseURL }) => {
  const page = host.page;
  await openHome(page);
  await page.getByLabel("הכינוי שלכם").fill(host.nickname);

  await exclusive("quickplay", baseURL ?? "", async () => {
    await page.getByRole("button", { name: /^משחק מהיר/ }).click();
    // The quick-play lobby before the game: the button, its hint, and the note that people can still come.
    const playBots = page.getByRole("button", { name: /^שחקו נגד בוטים/ });
    await expect(playBots).toBeEnabled();
    await expect(playBots).toContainText("בוטים ממלאים את המקומות הפנויים, והמשחק מתחיל עכשיו");
    await expect(page.getByText("המשחק מתחיל כשמצטרפים מספיק שחקנים. אפשר לחכות כאן.")).toBeVisible();
    expect(await checkA11y(page, "quick-play lobby", playBots)).toBe("checked");

    await playBots.click();
    // Round 1 at once, not after a countdown or a wait for people.
    await expect(page.getByText(/^סיבוב 1 מתוך \d+$/)).toBeVisible({ timeout: PHASE_TIMEOUT });
  });

  let rounds = 1;
  for (let round = 1; round <= rounds; round++) {
    const view = await readRound(page);
    expect(view.round).toBe(round);
    rounds = view.rounds;
    const [word] = validAnswers(view.category, view.letter, 1);
    await answer(page, word!);

    // Every player's line, the bots' too: each bot's tagged, the player's own isn't.
    const lines = await resultLines(page, round);
    const mine = lines.filter({ has: page.locator("bdi.mine") });
    await expect(mine).toHaveCount(1);
    await expect(mine.locator(".verdict")).toHaveText("✓ נכון");
    await expect(mine.locator(".tag")).toHaveCount(0);
    const bots = lines.filter({ has: page.locator(".tag", { hasText: BOT }) });
    await expect(bots.first()).toBeVisible();
    expect(await lines.count(), "bots fill the table to four").toBeGreaterThanOrEqual(4);
  }
  expect(rounds, "the stack runs short games (RAREBIT_MAX_ROUNDS=2)").toBeLessThanOrEqual(3);

  // The final ranking: the bots in it, tagged; the player's own row, not.
  const end = page.getByRole("heading", { level: 1, name: "המשחק נגמר" });
  await expect(end).toBeVisible({ timeout: PHASE_TIMEOUT });
  const rows = page.locator("ul.players > li");
  expect(await rows.count(), "bots fill the table to four").toBeGreaterThanOrEqual(4);
  const botRows = rows.filter({ has: page.locator(".tag", { hasText: BOT }) });
  expect(await botRows.count(), "at least one bot").toBeGreaterThanOrEqual(1);
  for (const name of await botRows.locator(".name").allTextContents()) expect(name.trim()).not.toBe("");
  const mine = rows.filter({ has: page.locator("bdi.mine") });
  await expect(mine).toHaveCount(1);
  await expect(mine.locator(".tag", { hasText: BOT })).toHaveCount(0);
  expect(Number(await mine.locator(".score").textContent()), "a list word every round scores").toBeGreaterThan(0);
  expect(await checkA11y(page, "final ranking with bots", end)).toBe("checked");
});
