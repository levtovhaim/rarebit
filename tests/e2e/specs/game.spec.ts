// A whole game, two players: each round shows a letter, a category and a counting timer; each player
// answers a listed word; the results give each answer a verdict in words and a mark, never colour alone;
// the last round's results too, and then the final ranking.
import { answer, expect, lineOf, PHASE_TIMEOUT, readRound, resultLines, secondsLeft, startGame, test, type Player } from "../support/game";
import { validAnswers } from "../support/words";

async function playRound(host: Player, guest: Player, round: number): Promise<number> {
  const view = await readRound(host.page);
  expect(view.round).toBe(round);
  // Both screens show the same round.
  await expect(guest.page.locator(".prompt .letter")).toHaveText(view.letter);
  await expect(guest.page.locator(".prompt .category strong")).toHaveText(view.category);
  const before = await secondsLeft(host.page);

  const [hostWord, guestWord] = validAnswers(view.category, view.letter, 2);
  await Promise.all([answer(host.page, hostWord!), answer(guest.page, guestWord!)]);

  // The timer counts down (it's read from the server's deadline, once a second).
  await expect.poll(() => secondsLeft(host.page)).toBeLessThan(before);
  return view.rounds;
}

test("two players play a game to the final ranking", async ({ host, guest }) => {
  await startGame(host, guest);
  const rounds = await playRound(host, guest, 1);
  expect(rounds, "the stack runs short games (RAREBIT_MAX_ROUNDS=2)").toBeLessThanOrEqual(3);

  for (let round = 1; round <= rounds; round++) {
    if (round > 1) await playRound(host, guest, round);
    // Every round's results, the last one's too (ADR 0121): then the next round, or the final ranking.
    for (const p of [host, guest]) {
      const lines = await resultLines(p.page, round);
      await expect(lines).toHaveCount(2);
      for (const name of [host.nickname, guest.nickname]) {
        const line = lineOf(lines, name);
        await expect(line.locator(".verdict")).toHaveText("✓ נכון");
        await expect(line.locator(".points")).toHaveText(/^\+\d+$/);
      }
      await expect(p.page.getByText(round === rounds ? "הדירוג הסופי בעוד" : "הסיבוב הבא בעוד", { exact: true })).toBeVisible();
    }
  }

  // The final ranking: both players, highest score first, and the winner (or a tie) named above it.
  for (const p of [host, guest]) {
    await expect(p.page.getByRole("heading", { name: "המשחק נגמר" })).toBeVisible({ timeout: PHASE_TIMEOUT });
    const rows = p.page.locator("ul.players > li");
    await expect(rows).toHaveCount(2);
    const scores = (await rows.locator(".score").allTextContents()).map(Number);
    expect(scores.every((s) => Number.isInteger(s) && s > 0), `both scored: ${scores}`).toBe(true);
    expect(scores[0]).toBeGreaterThanOrEqual(scores[1]!);
    const top = (await rows.locator(".name").allTextContents()).filter((_, i) => scores[i] === scores[0]).sort();
    await expect(p.page.getByText(top.length > 1 ? "תיקו במקום הראשון" : "במקום הראשון", { exact: true })).toBeVisible();
    expect((await p.page.locator(".winner").allTextContents()).sort()).toEqual(top);
  }
});
