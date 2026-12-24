// A word of a category the round's one refuses (a plant as a dish, ADR 0194): the validator says invalid
// with the reason "refused", the room doesn't vote on it, and its line in the results carries the reason,
// for the players. No other line has the field.
import { describe, expect, it } from "vitest";
import { engineHarness, privateRoom } from "./engine-harness.js";

/** The validator as it answers in the food category: אגס is a plant, אורז לבן a dish. */
const food = {
  async validate(_category: string, _letter: string, answer: string) {
    if (answer === "אגס") return { result: "invalid" as const, reason: "refused" as const, key: answer };
    if (answer === "אורז לבן") return { result: "valid" as const, key: "אורזלבנ" };
    return { result: "invalid" as const, key: answer };
  },
};

describe("a refused word", () => {
  it.each([
    { name: "a dish", other: "אורז לבן", line: { verdict: "valid", points: 10, strike: false } },
    { name: "any other invalid answer", other: "ארון", line: { verdict: "invalid", points: 0, strike: true } },
  ])("takes a strike with no vote, and says why, next to $name", async ({ other, line }) => {
    const h = engineHarness({ MAX_ROUNDS: "1" }, food);
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await h.engine.answer(code, host.player.id, 1, "אגס");
    await h.engine.answer(code, guest.player.id, 1, other);
    const room = await h.next(code);

    expect(room.phase).toBe("results"); // not voting
    expect(h.names(code)).not.toContain("vote:start");
    const sent = h.events.find((e) => e.room === code && e.event === "round:results")!.payload;
    const byPlayer = new Map(sent.answers.map((l: { playerId: string }) => [l.playerId, l]));
    expect(byPlayer.get(host.player.id)).toMatchObject({ answer: "אגס", verdict: "invalid", reason: "refused", points: 0, strike: true });
    expect(byPlayer.get(guest.player.id)).toMatchObject({ answer: other, ...line });
    expect(byPlayer.get(guest.player.id)).not.toHaveProperty("reason");
  });
});
