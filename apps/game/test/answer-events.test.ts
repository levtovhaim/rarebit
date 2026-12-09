// The answers stream's entries (ADR 0148): written with the round's result, one per scored answer of a person,
// each with an id ingest can keep one row per (room, round, player), in the order the game's README lists.
import { describe, expect, it } from "vitest";
import { answerEvents, GRACE_MS } from "../src/engine.js";
import type { Room } from "../src/room.js";
import { engineHarness, privateRoom } from "./engine-harness.js";

/** The fields of an entry, in order: the game's README → State in Redis → Answer events. */
const FIELDS = ["answer_id", "room", "room_type", "round", "category", "letter", "player", "answer", "verdict", "points", "at"];

describe("the answers stream", () => {
  it("gets each scored answer with the round's result, an id per answer, its fields in order", async () => {
    const h = engineHarness();
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.answer(code, guest.player.id, 1, "אטלנטיס"); // unknown: the room votes
    expect((await h.next(code)).phase).toBe("voting");
    expect(h.store.stream).toEqual([]); // nothing before the result
    await h.engine.vote(code, host.player.id, 1, guest.player.id, true);
    const results = await h.next(code);
    expect(results.phase).toBe("results");

    expect(h.store.stream.map((e) => Object.keys(e))).toEqual([FIELDS, FIELDS]);
    const byPlayer = new Map(h.store.stream.map((e) => [e.player, e]));
    expect(byPlayer.get(host.player.id)).toEqual({
      answer_id: `${code}:1:${host.player.id}`,
      room: code,
      room_type: "private",
      round: "1",
      category: "country",
      letter: "א",
      player: host.player.id,
      answer: "אוסטריה",
      verdict: "valid",
      points: "10",
      at: new Date(h.now()).toISOString(),
    });
    expect(byPlayer.get(guest.player.id)).toMatchObject({ answer_id: `${code}:1:${guest.player.id}`, answer: "אטלנטיס", verdict: "accepted", points: "10" });

    // The next round's entries have ids of their own.
    await h.next(code); // round 2
    await h.engine.answer(code, host.player.id, 2, "ארגנטינה");
    await h.next(code);
    const ids = h.store.stream.map((e) => e.answer_id);
    expect(ids).toHaveLength(4);
    expect(new Set(ids).size).toBe(4);
    expect(h.store.stream.slice(2).map((e) => [e.round, e.verdict])).toEqual([
      ["2", "valid"],
      ["2", "empty"],
    ]);
  });

  it("gets a round's answers once when two pods finish it together", async () => {
    const h = engineHarness({ MAX_ROUNDS: "1" });
    const other = h.pod();
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.answer(code, guest.player.id, 1, "ארגנטינה");
    const { deadline } = await h.room(code);
    h.tick(deadline! + GRACE_MS - h.now());
    await Promise.all([h.engine.advance(code), other.engine.advance(code)]);
    expect((await h.room(code)).phase).toBe("results");
    expect(h.store.stream.map((e) => e.answer_id).sort()).toEqual([`${code}:1:${host.player.id}`, `${code}:1:${guest.player.id}`].sort());
  });

  it("says rejected for an unknown answer the room turned down, keeps a blocked answer's text out, and skips bots and the canary", async () => {
    const h = engineHarness();
    const { code, host, guest } = await privateRoom(h);
    const room = await h.room(code);
    const bot = { ...room.players[0]!, id: "bot-1", nickname: "בוטי", bot: true };
    const played: Room = {
      ...room,
      round: 3,
      players: [...room.players, bot],
      lastResults: {
        round: 3,
        letter: "ב",
        category: { id: "country", name: "ארץ" },
        answers: [
          { playerId: host.player.id, nickname: "דני", answer: "בלגיה", verdict: "unknown", final: "invalid", points: 0, strike: true },
          { playerId: guest.player.id, nickname: "רותי", answer: "", verdict: "blocked", final: "invalid", points: 0, strike: true },
          { playerId: "bot-1", nickname: "בוטי", answer: "ברזיל", verdict: "valid", final: "valid", points: 10, strike: false },
        ],
      },
    };
    expect(answerEvents(played, 0).map((e) => [e.answer_id, e.answer, e.verdict, e.round, e.letter])).toEqual([
      [`${code}:3:${host.player.id}`, "בלגיה", "rejected", "3", "ב"],
      [`${code}:3:${guest.player.id}`, "", "blocked", "3", "ב"],
    ]);
    expect(answerEvents({ ...played, synthetic: true }, 0)).toEqual([]);
    expect(answerEvents({ ...played, lastResults: null }, 0)).toEqual([]);
  });
});
