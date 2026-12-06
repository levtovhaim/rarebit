// The last round's results: shown like every round's (the results phase), and named as the last.
import { describe, expect, it } from "vitest";
import { T } from "../src/copy";
import { isFinalResults } from "../src/phase";
import type { PublicPlayer, RoomSnapshot } from "../src/protocol";
import { initialState, reducer, type Seat } from "../src/store";

const player = (id: string, over: Partial<PublicPlayer> = {}): PublicPlayer => ({
  id,
  nickname: id,
  score: 0,
  strikes: 0,
  eliminated: false,
  left: false,
  connected: true,
  ...over,
});

function room(over: Partial<RoomSnapshot> = {}): RoomSnapshot {
  return {
    code: "K7Q2MX",
    type: "private",
    phase: "results",
    hostId: "p1",
    players: [player("p1"), player("p2")],
    round: 2,
    maxRounds: 2,
    letter: "ב",
    category: { id: "animal", name: "חי" },
    deadline: 15_000,
    serverNow: 10_000,
    voting: null,
    lastResults: {
      round: 2,
      letter: "ב",
      category: { id: "animal", name: "חי" },
      answers: [{ playerId: "p1", nickname: "p1", answer: "ברווז", verdict: "valid", final: "valid", points: 10, strike: false }],
    },
    winners: null,
    notice: null,
    ...over,
  };
}

describe("the last round's results", () => {
  it.each([
    { name: "after the last round", over: {}, final: true },
    { name: "after an earlier round", over: { round: 1 }, final: false },
    { name: "with one player left in the game", over: { round: 1, players: [player("p1"), player("p2", { left: true })] }, final: true },
    { name: "with the others eliminated", over: { round: 1, players: [player("p1"), player("p2", { eliminated: true })] }, final: true },
    { name: "in another phase", over: { phase: "round" as const }, final: false },
    { name: "once the game ended", over: { phase: "ended" as const }, final: false },
  ])("are the final ones $name: $final", ({ over, final }) => {
    expect(isFinalResults(room(over))).toBe(final);
  });

  it("stay on screen until the end comes, then the final ranking keeps them", () => {
    const seat: Seat = { roomCode: "K7Q2MX", playerId: "p1", token: "t", nickname: "p1" };
    let s = reducer(initialState, { type: "seated", seat, room: room({ phase: "round", lastResults: null }), receivedAt: 10_000 });
    s = reducer(s, { type: "state", room: room(), receivedAt: 10_000 });
    expect(s.room?.phase).toBe("results");
    expect(s.room?.lastResults?.round).toBe(2);
    expect(s.phase).toEqual({ deadline: 15_000, ms: 5000 }); // the pause before the final ranking, on the timer
    s = reducer(s, { type: "state", room: room({ phase: "ended", deadline: null, winners: ["p1"] }), receivedAt: 15_000 });
    expect(s.room?.phase).toBe("ended");
    expect(s.room?.lastResults?.round).toBe(2);
  });

  it("names the wait for the final ranking", () => {
    expect(T.finalRankingIn).not.toBe(T.nextRoundIn);
    expect(T.lastRound).toMatch(/האחרון/);
  });
});
