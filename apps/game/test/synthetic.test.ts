// The synthetic canary's rooms (ADR 0140): played like any private room, kept out of the players' figures. Their
// answers never reach the answers stream (so never rarity) nor game_answers_total, their rounds and rooms have
// counters of their own, and the active-rooms gauge doesn't count them.
import { describe, expect, it } from "vitest";
import { snapshot } from "../src/room.js";
import { engineHarness } from "./engine-harness.js";

const lines = async (h: ReturnType<typeof engineHarness>, name: string) =>
  (await h.metrics.registry.getSingleMetricAsString(name)).split("\n").filter((l) => !l.startsWith("#"));

/** A room of two, its first round answered (one valid answer, one invalid) and scored. */
async function playedRound(h: ReturnType<typeof engineHarness>, synthetic: boolean) {
  const host = await h.engine.createPrivate("דני", `conn-host-${synthetic}`, synthetic);
  const guest = await h.engine.joinPrivate(host.room.code, "רותי", `conn-guest-${synthetic}`);
  const code = host.room.code;
  await h.engine.start(code, host.player.id);
  await h.next(code); // round 1 starts
  await h.engine.answer(code, host.player.id, 1, "אוסטריה");
  await h.engine.answer(code, guest.player.id, 1, "אבטיח");
  const results = await h.next(code);
  expect(results.phase).toBe("results");
  return { code, host, guest, results };
}

describe("a synthetic room", () => {
  it("is played and scored like any private room, and says nothing about it to its players", async () => {
    const h = engineHarness();
    const { code, host, results } = await playedRound(h, true);
    expect(results.synthetic).toBe(true);
    expect(results.lastResults!.answers.find((a) => a.playerId === host.player.id)).toMatchObject({ verdict: "valid", points: 10 });
    expect(h.names(code)).toContain("round:results");
    expect(JSON.stringify(snapshot(results, h.now()))).not.toContain("synthetic");
  });

  it("keeps its answers out of the stream and the players' counters, and counts its round and room apart", async () => {
    const h = engineHarness();
    await playedRound(h, true);
    expect(h.store.stream).toEqual([]);
    expect(await lines(h, "game_answers_total")).toEqual([]);
    expect(await lines(h, "game_rounds_total")).toEqual(["game_rounds_total 0"]);
    expect(await lines(h, "game_rooms_created_total")).toEqual(['game_rooms_created_total{type="private"} 0', 'game_rooms_created_total{type="public"} 0']);
    expect(await lines(h, "game_synthetic_rounds_total")).toEqual(["game_synthetic_rounds_total 1"]);
    expect(await lines(h, "game_synthetic_rooms_total")).toEqual(["game_synthetic_rooms_total 1"]);
    expect(await h.store.activeRooms()).toEqual({ private: 0, public: 0 });
  });

  it("leaves a player's room in the same game server counted as before", async () => {
    const h = engineHarness();
    await playedRound(h, true);
    const { code } = await playedRound(h, false);
    expect(h.store.stream.map((e) => e.room)).toEqual([code, code]);
    expect((await lines(h, "game_answers_total")).sort()).toEqual(['game_answers_total{result="invalid"} 1', 'game_answers_total{result="valid"} 1']);
    expect(await lines(h, "game_rounds_total")).toEqual(["game_rounds_total 1"]);
    expect(await lines(h, "game_synthetic_rounds_total")).toEqual(["game_synthetic_rounds_total 1"]);
    expect(await h.store.activeRooms()).toEqual({ private: 1, public: 0 });
  });

  it("passes its mark to the new game a rematch opens", async () => {
    const h = engineHarness({ MAX_ROUNDS: "1" });
    const { code, host } = await playedRound(h, true);
    expect((await h.next(code)).phase).toBe("ended");
    const again = await h.engine.rematch(code, host.player.id, "conn-host-again");
    expect((await h.room(again.room.code)).synthetic).toBe(true);
    expect(await lines(h, "game_rooms_created_total")).toEqual(['game_rooms_created_total{type="private"} 0', 'game_rooms_created_total{type="public"} 0']);
  });

  it("counts in the product counters under canary=\"true\" only, and not in their rounds (ADR 0141)", async () => {
    const h = engineHarness({ MAX_ROUNDS: "1" });
    const { code } = await playedRound(h, true);
    expect((await h.next(code)).phase).toBe("ended");
    const nonZero = async (name: string) => (await lines(h, name)).filter((l) => !l.endsWith(" 0"));
    expect(await nonZero("game_games_started_total")).toEqual(['game_games_started_total{mode="private",canary="true"} 1']);
    expect(await nonZero("game_games_ended_total")).toEqual(['game_games_ended_total{mode="private",canary="true",outcome="completed"} 1']);
    expect(await nonZero("game_rounds_finished_total")).toEqual([]);
  });

  it("is never the default: a room created without the mark has none", async () => {
    const h = engineHarness();
    const host = await h.engine.createPrivate("דני", "conn-host");
    expect("synthetic" in (await h.room(host.room.code))).toBe(false);
  });
});
