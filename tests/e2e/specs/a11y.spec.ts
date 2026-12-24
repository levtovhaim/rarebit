// Accessibility, screen by screen (ADR 0126): axe-core's WCAG 2 A and AA rules on every screen a game
// reaches (home, the lobby, a round, the room vote, the results, the final ranking), and no violation
// allowed. And what a screen-reader user meets when the game changes screen by itself: focus on the new
// screen's heading, except a round, where it's in the answer field; the results' heading carries the
// player's own line.
import { answer, createRoom, expect, joinRoom, openHome, PHASE_TIMEOUT, readRound, test } from "../support/game";
import { checkA11y, focused } from "../support/axe";
import { unknownAnswer, validAnswers } from "../support/words";

const escape = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

test("every screen of a game passes axe, and a new screen takes focus to its heading", async ({ host, guest }) => {
  const page = host.page;

  await openHome(page);
  expect(await checkA11y(page, "home", page.getByRole("heading", { level: 1, name: /טיק טאק אות/ }))).toBe("checked");

  const code = await createRoom(host);
  await expect.poll(() => focused(page), "the lobby's heading takes focus").toMatch(/^h1 קוד החדר:/);
  await joinRoom(guest, code);
  const start = page.getByRole("button", { name: "התחלת המשחק" });
  await expect(start).toBeEnabled();
  expect(await checkA11y(page, "lobby", start)).toBe("checked");

  await start.click();
  // The round, the vote and the results last seconds: a screen that changed while axe ran is checked in the
  // next round (a game has two with the short-game settings, ADR 0119).
  const pending = new Set(["round", "vote", "results"]);
  let rounds = 1;
  for (let round = 1; round <= rounds; round++) {
    const view = await readRound(page);
    expect(view.round).toBe(round);
    rounds = view.rounds;
    await expect.poll(() => focused(page), "the round's answer field has focus, to type at once").toBe("input#answer");

    // The host answers a listed word; the guest's answer is no word, so the room votes on it.
    const [word] = validAnswers(view.category, view.letter, 1);
    await Promise.all([answer(page, word!), answer(guest.page, unknownAnswer(view.letter))]);
    if (pending.has("round") && (await checkA11y(page, "round", page.locator("#answer"))) === "checked") pending.delete("round");

    const vote = page.getByRole("heading", { level: 1, name: "הצבעה" });
    await expect(vote).toBeVisible({ timeout: PHASE_TIMEOUT });
    await expect.poll(() => focused(page), "the vote's heading takes focus").toBe("h1 הצבעה");
    if (pending.has("vote") && (await checkA11y(page, "vote", vote)) === "checked") pending.delete("vote");

    // The host is the only one who can vote on the guest's answer, so the vote ends with theirs, well before
    // its 15 seconds are up (ADR 0193), and both see how it went. When axe took more than 5 of them, the vote's
    // own end passes here too: apps/game/test/vote.test.ts is what proves the early one.
    await page.getByRole("button", { name: "מקבלים" }).click();
    const results = page.getByRole("heading", { level: 1, name: `תוצאות סיבוב ${round}` });
    await expect(results).toBeVisible({ timeout: 10_000 });
    await expect(page.getByText("התקבל בהצבעה · 1 בעד, 0 נגד")).toBeVisible();
    await expect(guest.page.getByText("התקבל בהצבעה · 1 בעד, 0 נגד")).toBeVisible();
    await expect.poll(() => focused(page), "the results' heading takes focus").toBe(`h1 תוצאות סיבוב ${round}`);
    // Read with the heading: the player's own answer, its verdict and the points.
    await expect(results).toHaveAccessibleDescription(new RegExp(`^התשובה שלכם: ${escape(word!)}\\. נכון\\. (\\d+ נקודות|נקודה אחת)\\.$`));
    if (pending.has("results") && (await checkA11y(page, "results", results)) === "checked") pending.delete("results");
  }

  const end = page.getByRole("heading", { level: 1, name: "המשחק נגמר" });
  await expect(end).toBeVisible({ timeout: PHASE_TIMEOUT });
  await expect.poll(() => focused(page), "the final ranking's heading takes focus").toBe("h1 המשחק נגמר");
  expect(await checkA11y(page, "final ranking", end)).toBe("checked");

  expect([...pending], "screens that changed while axe ran, in every round").toEqual([]);
});
