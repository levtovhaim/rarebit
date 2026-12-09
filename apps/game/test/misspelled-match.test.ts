// A misspelled answer the validator matches to a word-list entry (a spelling variant or a one-letter
// typo) comes back with that entry's key, the one its correct spelling gets. The game counts answers
// with the same key as the same answer, so the two share their points: a typo of a common answer
// doesn't score as unique.
import { describe, expect, it } from "vitest";
import { engineHarness, privateRoom } from "./engine-harness.js";

/** The validator as it answers for a typo of אוסטריה: valid, a fuzzy match, the entry's key. */
const typoOfAnEntry = {
  async validate(_category: string, _letter: string, answer: string) {
    if (answer === "אוסטריה" || answer === "אוסטרייה") return { result: "valid" as const, key: "אוסטריה" };
    if (answer === "ארגנטינה") return { result: "valid" as const, key: "ארגנטינה" };
    return { result: "invalid" as const, key: answer };
  },
};

describe("a misspelled match", () => {
  it("shares the points of the entry it matched: 5 each, not 10", async () => {
    const h = engineHarness({ MAX_ROUNDS: "1" }, typoOfAnEntry);
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.answer(code, guest.player.id, 1, "אוסטרייה");
    const results = await h.next(code);
    const byPlayer = new Map(results.lastResults!.answers.map((l) => [l.playerId, l]));
    expect(byPlayer.get(host.player.id)).toMatchObject({ answer: "אוסטריה", verdict: "valid", points: 5 });
    expect(byPlayer.get(guest.player.id)).toMatchObject({ answer: "אוסטרייה", verdict: "valid", points: 5 });
  });

  it("still scores 10 next to a different entry", async () => {
    const h = engineHarness({ MAX_ROUNDS: "1" }, typoOfAnEntry);
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await h.engine.answer(code, host.player.id, 1, "ארגנטינה");
    await h.engine.answer(code, guest.player.id, 1, "אוסטרייה");
    const results = await h.next(code);
    const byPlayer = new Map(results.lastResults!.answers.map((l) => [l.playerId, l]));
    expect(byPlayer.get(host.player.id)).toMatchObject({ points: 10 });
    expect(byPlayer.get(guest.player.id)).toMatchObject({ answer: "אוסטרייה", points: 10 });
  });
});
