// The last round shows its results like every other round, and only then does the game end (ADR 0121).
import { describe, expect, it } from "vitest";
import { engineHarness, privateRoom } from "./engine-harness.js";

describe("the end of a game", () => {
  it("shows the last round's results for RESULTS_SECONDS, then ends with the final ranking", async () => {
    const h = engineHarness({ MAX_ROUNDS: "2", RESULTS_SECONDS: "5" });
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);

    // Round 1, and its results with a deadline for the next round.
    expect((await h.next(code)).phase).toBe("round");
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    let room = await h.next(code);
    expect(room).toMatchObject({ phase: "results", round: 1, winners: null });

    // Round 2 is the last one: its results get the same pause, with no winners yet and no game:end.
    expect((await h.next(code)).phase).toBe("round");
    await h.engine.answer(code, guest.player.id, 2, "ארגנטינה");
    room = await h.next(code);
    expect(room.phase).toBe("results");
    expect(room.lastResults?.round).toBe(2);
    expect(room.winners).toBeNull();
    expect(room.deadline).toBe(h.now() + 5000);
    expect(h.names(code)).not.toContain("game:end");
    const results = h.events.filter((e) => e.event === "round:results").map((e) => e.payload.round);
    expect(results).toEqual([1, 2]);

    // After the pause: the end, the winners from the final totals, and the last results kept.
    room = await h.next(code);
    expect(room).toMatchObject({ phase: "ended", deadline: null, round: 2, lastResults: { round: 2 } });
    expect(room.winners?.sort()).toEqual([guest.player.id, host.player.id].sort()); // 10 points each
    const names = h.names(code);
    expect(names.indexOf("game:end")).toBeGreaterThan(names.lastIndexOf("round:results"));
    const end = h.events.find((e) => e.event === "game:end")!.payload;
    expect(end.standings.map((s: { score: number; strikes: number }) => [s.score, s.strikes])).toEqual([
      [10, 1],
      [10, 1],
    ]);
    // No third round after the end.
    expect(h.names(code).filter((n) => n === "round:start")).toHaveLength(2);
  });

  it("shows the results first when the game ends early, with one player left", async () => {
    const h = engineHarness({ MAX_ROUNDS: "5" });
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code);
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.leave(code, guest.player.id); // out of the game: one player left in it

    let room = await h.next(code);
    expect(room).toMatchObject({ phase: "results", round: 1, lastResults: { round: 1 }, winners: null });
    room = await h.next(code);
    expect(room).toMatchObject({ phase: "ended", round: 1, winners: [host.player.id] });
    expect(h.names(code).filter((n) => n === "round:start")).toHaveLength(1);
  });

  it("ends after the results, not with another round, when the last players leave during them", async () => {
    const h = engineHarness({ MAX_ROUNDS: "5" });
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code);
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.answer(code, guest.player.id, 1, "ארגנטינה");
    expect((await h.next(code)).phase).toBe("results"); // two players in it: the game goes on
    await h.engine.leave(code, guest.player.id);

    const room = await h.next(code);
    expect(room.phase).toBe("ended");
    expect(room.round).toBe(1);
  });
});
