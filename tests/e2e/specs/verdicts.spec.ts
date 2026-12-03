// The validator's rules, as a player sees them: an answer that starts with another letter is ruled wrong
// and costs a strike, shown in words and marks. @stack: the verdict is the real validator's (wrong_letter,
// after Hebrew normalization), which the fake game doesn't reproduce.
import { answer, expect, lineOf, readRound, resultLines, startGame, test } from "../support/game";
import { validAnswers, wrongLetterAnswer } from "../support/words";

test("a wrong letter is ruled wrong, with a strike @stack", async ({ host, guest }) => {
  await startGame(host, guest);
  const view = await readRound(host.page);
  const wrong = wrongLetterAnswer(view.category, view.letter);
  const [right] = validAnswers(view.category, view.letter, 1);
  await Promise.all([answer(host.page, wrong), answer(guest.page, right!)]);

  const lines = await resultLines(host.page, view.round);
  const hostLine = lineOf(lines, host.nickname);
  await expect(hostLine.locator(".answer")).toHaveText(wrong);
  await expect(hostLine.locator(".verdict")).toHaveText("✗ לא נכון · פסילה");
  await expect(hostLine.locator(".points")).toHaveText("✗");
  await expect(lineOf(lines, guest.nickname).locator(".verdict")).toHaveText("✓ נכון");

  // The strike shows in the standings as a mark with a spoken label.
  const standing = lineOf(host.page.locator("ul.players > li"), host.nickname);
  await expect(standing.getByLabel("1 פסילה")).toHaveText("✗");
});
