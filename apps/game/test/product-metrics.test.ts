// The product analytics (ADR 0141): games started and how they ended, rounds finished and seats given up
// by round number, by mode (private, public, bots) and canary. Counts only: no label names a room, a
// player, a nickname, an answer or an address, which is what the privacy notice says of the metrics.
import { describe, expect, it } from "vitest";
import { roundLabel } from "../src/metrics.js";
import { engineHarness, privateRoom } from "./engine-harness.js";

type Harness = ReturnType<typeof engineHarness>;

/** The series of one metric, as Prometheus reads them, without the # lines. */
const series = async (h: Harness, name: string) =>
  (await h.metrics.registry.getSingleMetricAsString(name)).split("\n").filter((l) => l !== "" && !l.startsWith("#"));

/** The non-zero series of one metric. */
const counted = async (h: Harness, name: string) => (await series(h, name)).filter((l) => !l.endsWith(" 0"));

/** Plays the running round: each of `ids` gives a valid answer, then the round is scored (results). */
async function playRound(h: Harness, code: string, ids: string[]) {
  const { round } = await h.room(code);
  for (const id of ids) await h.engine.answer(code, id, round, "אוסטריה");
  const results = await h.next(code);
  expect(results).toMatchObject({ phase: "results", round });
}

describe("product metrics", () => {
  it("count a private game played to the end: started, every round finished, completed", async () => {
    const h = engineHarness({ MAX_ROUNDS: "2" });
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await playRound(h, code, [host.player.id, guest.player.id]);
    await h.next(code); // round 2
    await playRound(h, code, [host.player.id, guest.player.id]);
    expect(await h.next(code)).toMatchObject({ phase: "ended" });

    expect(await counted(h, "game_games_started_total")).toEqual(['game_games_started_total{mode="private",canary="false"} 1']);
    expect(await counted(h, "game_rounds_finished_total")).toEqual([
      'game_rounds_finished_total{mode="private",canary="false",round="01"} 1',
      'game_rounds_finished_total{mode="private",canary="false",round="02"} 1',
    ]);
    expect(await counted(h, "game_games_ended_total")).toEqual([
      'game_games_ended_total{mode="private",canary="false",outcome="completed"} 1',
    ]);
    expect(await counted(h, "game_leaves_in_round_total")).toEqual([]);
  });

  it("count a leave by the round it was in, and a game the leave cut short as ended early", async () => {
    const h = engineHarness({ MAX_ROUNDS: "3" });
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await playRound(h, code, [host.player.id, guest.player.id]);
    await h.next(code); // round 2
    await h.engine.leave(code, guest.player.id);
    await playRound(h, code, [host.player.id]);
    expect(await h.next(code)).toMatchObject({ phase: "ended", round: 2 }); // one player left: the ranking now

    expect(await counted(h, "game_leaves_in_round_total")).toEqual([
      'game_leaves_in_round_total{mode="private",canary="false",round="02"} 1',
    ]);
    // The same leave in the counter without the round.
    expect(await counted(h, "game_leaves_total")).toEqual(['game_leaves_total{when="game"} 1']);
    expect(await counted(h, "game_games_ended_total")).toEqual([
      'game_games_ended_total{mode="private",canary="false",outcome="ended_early"} 1',
    ]);
  });

  it("count a game the last person left as abandoned, with mode bots for a game with bots", async () => {
    const h = engineHarness();
    const me = await h.engine.joinQuickplay("דני", "conn-1");
    const code = me.room.code;
    await h.engine.addBots(code, me.player.id);
    await h.next(code); // round 1
    await h.engine.leave(code, me.player.id);

    expect(await h.store.getRoom(code)).toBeNull(); // bots alone don't keep a room (ADR 0127)
    expect(await counted(h, "game_games_started_total")).toEqual(['game_games_started_total{mode="bots",canary="false"} 1']);
    expect(await counted(h, "game_leaves_in_round_total")).toEqual([
      'game_leaves_in_round_total{mode="bots",canary="false",round="01"} 1',
    ]);
    expect(await counted(h, "game_games_ended_total")).toEqual([
      'game_games_ended_total{mode="bots",canary="false",outcome="abandoned"} 1',
    ]);
  });

  it("count a quick-play game with people as public", async () => {
    const h = engineHarness({ QUICKPLAY_MIN_PLAYERS: "2", QUICKPLAY_COUNTDOWN_SECONDS: "0" });
    const a = await h.engine.joinQuickplay("דני", "conn-a");
    await h.engine.joinQuickplay("רותי", "conn-b");
    expect(await h.next(a.room.code)).toMatchObject({ phase: "round", round: 1 });
    expect(await counted(h, "game_games_started_total")).toEqual(['game_games_started_total{mode="public",canary="false"} 1']);
  });

  it("count a canary's game apart, under canary=\"true\", so a dashboard can leave it out", async () => {
    const h = engineHarness({ MAX_ROUNDS: "1" });
    const { code, host, guest } = await privateRoom(h);
    await h.store.updateRoom(code, (r) => ({ ...r, synthetic: true as const })); // as the canary's connection marks it (ADR 0140)
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await playRound(h, code, [host.player.id, guest.player.id]);
    await h.next(code); // the end

    expect(await counted(h, "game_games_started_total")).toEqual(['game_games_started_total{mode="private",canary="true"} 1']);
    expect(await counted(h, "game_games_ended_total")).toEqual([
      'game_games_ended_total{mode="private",canary="true",outcome="completed"} 1',
    ]);
    // Its rounds aren't: game_rounds_finished_total counts the rounds game_rounds_total does, never the canary's.
    expect(await counted(h, "game_rounds_finished_total")).toEqual([]);
  });

  it("have every players' game series from the start, at 0, so a rate has a series before the first game", async () => {
    const h = engineHarness();
    expect(await series(h, "game_games_started_total")).toHaveLength(3);
    expect(await series(h, "game_games_ended_total")).toHaveLength(9);
    expect(await counted(h, "game_games_started_total")).toEqual([]);
    expect(await counted(h, "game_games_ended_total")).toEqual([]);
  });

  it("label the round number in two digits, 01 to 10, then 11+, so the labels sort in round order", () => {
    const labels = [1, 2, 9, 10, 11, 12, 30].map(roundLabel);
    expect(labels).toEqual(["01", "02", "09", "10", "11+", "11+", "11+"]);
    expect([...new Set(labels)].sort()).toEqual(["01", "02", "09", "10", "11+"]);
  });

  it("never label a game metric with who played: label names from a short list, no nickname, room or player id", async () => {
    const h = engineHarness({ MAX_ROUNDS: "2" });
    const { code, host, guest } = await privateRoom(h);
    const third = await h.engine.joinPrivate(code, "Noa", "conn-c");
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await playRound(h, code, [host.player.id, guest.player.id, third.player.id]);
    await h.next(code); // round 2
    await h.engine.leave(code, third.player.id);
    await playRound(h, code, [host.player.id, guest.player.id]);
    await h.next(code); // the end

    // Every label any game_ metric has today; a new one is a decision to make here, against the notice.
    const allowed = ["type", "result", "field", "reason", "limit", "outcome", "when", "mode", "canary", "round", "le"];
    const who = [code, host.player.id, guest.player.id, third.player.id, "דני", "רותי", "Noa", "אוסטריה"];
    const metrics = (await h.metrics.registry.getMetricsAsJSON()).filter((m) => m.name.startsWith("game_"));
    expect(metrics.length).toBeGreaterThan(20);
    for (const m of metrics) {
      for (const v of m.values) {
        for (const [name, value] of Object.entries(v.labels ?? {})) {
          expect(allowed, `${m.name}: label ${name}`).toContain(name);
          expect(who, `${m.name}{${name}="${value}"}`).not.toContain(String(value));
        }
      }
    }
  });
});
