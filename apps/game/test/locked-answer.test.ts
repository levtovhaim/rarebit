// The answer a player locked in: acknowledged as stored, and handed back after a reload, a reconnect or a
// resync while its round runs (ADR 0122).
import { describe, expect, it } from "vitest";
import { MAX_ANSWER_CHARS } from "../src/rules.js";
import { engineHarness, privateRoom } from "./engine-harness.js";

async function roundRunning() {
  const h = engineHarness();
  const { code, host, guest } = await privateRoom(h);
  await h.engine.start(code, host.player.id);
  const room = await h.next(code);
  expect(room.phase).toBe("round");
  return { h, code, host: host.player.id, guest: guest.player.id };
}

describe("the answer locked in", () => {
  it.each([
    { sent: "אוסטריה", stored: "אוסטריה" },
    { sent: "  אוסטריה  ", stored: "אוסטריה" },
    { sent: "ארץ   ישראל", stored: "ארץ ישראל" },
    { sent: "א".repeat(MAX_ANSWER_CHARS + 10), stored: "א".repeat(MAX_ANSWER_CHARS) },
  ])("is acknowledged as the game stored it: $stored.length letters from $sent.length", async ({ sent, stored }) => {
    const { h, code, host } = await roundRunning();
    expect(await h.engine.answer(code, host, 1, sent)).toBe(stored);
    expect((await h.store.answers(code, 1)).get(host)).toBe(stored);
  });

  it("comes back for its player only, the last one sent, while the round runs", async () => {
    const { h, code, host, guest } = await roundRunning();
    let room = await h.room(code);
    expect(await h.engine.lockedAnswer(room, host)).toBeNull(); // nothing sent yet

    await h.engine.answer(code, host, 1, "ארגנטינה");
    await h.engine.answer(code, host, 1, " אוסטריה");
    room = await h.room(code);
    expect(await h.engine.lockedAnswer(room, host)).toEqual({ round: 1, answer: "אוסטריה" });
    expect(await h.engine.lockedAnswer(room, guest)).toBeNull();

    // Once the round is over, its results show the answer: nothing to hand back.
    room = await h.next(code);
    expect(room.phase).toBe("results");
    expect(await h.engine.lockedAnswer(room, host)).toBeNull();
  });

  it("is never handed back for another round", async () => {
    const { h, code, host } = await roundRunning();
    await h.engine.answer(code, host, 1, "אוסטריה");
    await h.next(code); // results of round 1
    const room = await h.next(code); // round 2
    expect(room).toMatchObject({ phase: "round", round: 2 });
    expect(await h.engine.lockedAnswer(room, host)).toBeNull();
  });

  it("never fails the resume it's read for: a store error gives no answer", async () => {
    const { h, code, host } = await roundRunning();
    await h.engine.answer(code, host, 1, "אוסטריה");
    const room = await h.room(code);
    h.store.answers = async () => {
      throw new Error("connection lost");
    };
    expect(await h.engine.lockedAnswer(room, host)).toBeNull();
  });
});
