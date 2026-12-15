// The answers stream's entries (ADR 0148): written with the round's result, one per scored answer of a person,
// each with an id ingest can keep one row per (room, round, player), in the order the game's README lists.
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { answerEvents, GRACE_MS } from "../src/engine.js";
import { snapshot, type Room } from "../src/room.js";
import { engineHarness, privateRoom } from "./engine-harness.js";

/** The fields of an entry, in order: the game's README → State in Redis → Answer events. */
const FIELDS = ["answer_id", "room", "room_type", "round", "category", "letter", "player", "answer", "verdict", "points", "at", "key"];

/**
 * The entry ingest's tests read (apps/ingest/testdata/answer-event.json): the contract between the two. A field the
 * game renames or drops fails here, not in ingest's Postgres.
 */
const CONTRACT = JSON.parse(readFileSync(new URL("../../ingest/testdata/answer-event.json", import.meta.url), "utf8")) as Record<string, string>;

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
    expect(Object.keys(CONTRACT)).toEqual(FIELDS);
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
      key: "אוסטריה", // the fake validator's key is the answer itself
    });
    expect(byPlayer.get(guest.player.id)).toMatchObject({
      answer_id: `${code}:1:${guest.player.id}`,
      answer: "אטלנטיס",
      verdict: "accepted",
      points: "10",
      key: "אטלנטיס",
    });
    // The players see the result without the keys (ADR 0169).
    expect(snapshot(results, h.now()).lastResults!.answers.every((line) => !("key" in line))).toBe(true);
    const sent = h.events.filter((e) => e.event === "round:results").map((e) => e.payload as { answers: object[] });
    expect(sent).toHaveLength(1);
    expect(sent[0]!.answers).toHaveLength(2);
    expect(sent[0]!.answers.every((line) => !("key" in line))).toBe(true);
    expect(results.lastResults!.answers.map((line) => line.key).sort()).toEqual(["אוסטריה", "אטלנטיס"].sort());

    // The next round's entries have ids of their own.
    await h.next(code); // round 2
    await h.engine.answer(code, host.player.id, 2, "ארגנטינה");
    await h.next(code);
    const ids = h.store.stream.map((e) => e.answer_id);
    expect(ids).toHaveLength(4);
    expect(new Set(ids).size).toBe(4);
    expect(h.store.stream.slice(2).map((e) => [e.round, e.verdict, e.key])).toEqual([
      ["2", "valid", "ארגנטינה"],
      ["2", "empty", ""],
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
          // Scored while the validator was down: the filter's fallback key, which isn't the validator's kind.
          { playerId: host.player.id, nickname: "דני", answer: "בלגיה", verdict: "unknown", final: "invalid", points: 0, strike: true, key: "~בלגיה" },
          { playerId: guest.player.id, nickname: "רותי", answer: "", verdict: "blocked", final: "invalid", points: 0, strike: true, key: "" },
          { playerId: "bot-1", nickname: "בוטי", answer: "ברזיל", verdict: "valid", final: "valid", points: 10, strike: false, key: "ברזיל" },
        ],
      },
    };
    expect(answerEvents(played, 0).map((e) => [e.answer_id, e.answer, e.verdict, e.round, e.letter, e.key])).toEqual([
      [`${code}:3:${host.player.id}`, "בלגיה", "rejected", "3", "ב", ""],
      [`${code}:3:${guest.player.id}`, "", "blocked", "3", "ב", ""],
    ]);
    // A room a game pod from before ADR 0169 wrote has no keys in its result: the entries get an empty one.
    const older: Room = { ...played, lastResults: { ...played.lastResults!, answers: played.lastResults!.answers.map(({ key: _key, ...line }) => line) } };
    expect(answerEvents(older, 0).map((e) => e.key)).toEqual(["", ""]);
    expect(answerEvents({ ...played, synthetic: true }, 0)).toEqual([]);
    expect(answerEvents({ ...played, lastResults: null }, 0)).toEqual([]);
  });
});
