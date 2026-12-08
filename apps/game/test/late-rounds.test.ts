// Rounds that advance late (#55): game_advance_lag_seconds when a room moves on, and
// game_rooms_overdue, read at scrape time, for rooms past their deadline that no pod advanced.
import { describe, expect, it } from "vitest";
import { GRACE_MS } from "../src/engine.js";
import { createMetrics, ROOM_OVERDUE_SECONDS } from "../src/metrics.js";
import { engineHarness, privateRoom } from "./engine-harness.js";

const lag = async (h: ReturnType<typeof engineHarness>) => {
  const values = (await h.metrics.advanceLagSeconds.get()).values;
  const of = (name: string) => values.find((v) => v.metricName === name)?.value ?? 0;
  return { count: of("game_advance_lag_seconds_count"), sum: of("game_advance_lag_seconds_sum") };
};

describe("game_advance_lag_seconds", () => {
  it("records how far past its deadline a room was when it moved on", async () => {
    const h = engineHarness();
    const { code, host } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    expect(await lag(h)).toEqual({ count: 0, sum: 0 });

    await h.next(code); // the countdown's end, just past the grace: on time
    expect((await h.room(code)).phase).toBe("round");
    let seen = await lag(h);
    expect(seen.count).toBe(1);
    expect(seen.sum).toBeCloseTo(GRACE_MS / 1000, 3);

    // The round, advanced ten seconds after its deadline: a backlog, or a pod that held the lease and died.
    h.tick((await h.room(code)).deadline! + 10_000 - h.now());
    await h.engine.advance(code);
    seen = await lag(h);
    expect(seen.count).toBe(2);
    expect(seen.sum).toBeCloseTo(GRACE_MS / 1000 + 10, 3);
    const bucket = async (le: number) =>
      (await h.metrics.advanceLagSeconds.get()).values.find(
        (v) => v.metricName === "game_advance_lag_seconds_bucket" && (v.labels as { le?: number }).le === le,
      )?.value;
    expect(await bucket(5)).toBe(1);
    expect(await bucket(10)).toBe(2);
  });

  it("records nothing for a room that isn't due", async () => {
    const h = engineHarness();
    const { code, host } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    await h.engine.advance(code); // the countdown hasn't ended
    expect(await lag(h)).toEqual({ count: 0, sum: 0 });
  });
});

describe("game_rooms_overdue", () => {
  it("counts rooms past their deadline by more than the threshold, in the in-memory store", async () => {
    const h = engineHarness();
    const { code, host } = await privateRoom(h);
    await h.engine.start(code, host.player.id);
    const deadline = (await h.room(code)).deadline!;
    expect(await h.store.overdueRooms(deadline - 1)).toBe(0);
    expect(await h.store.overdueRooms(deadline)).toBe(1);
    expect(ROOM_OVERDUE_SECONDS).toBe(15);
  });

  it("is read when Prometheus scrapes, and is 0 when the server can't ask", async () => {
    let overdue = 3;
    const gauges = {
      roomsActive: async () => ({ private: 0, public: 0 }),
      queueLength: async () => 0,
      playersConnected: () => 0,
      draining: () => false,
    };
    const m = createMetrics({ ...gauges, roomsOverdue: async () => overdue });
    expect(await m.registry.getSingleMetricAsString("game_rooms_overdue")).toContain("game_rooms_overdue 3");
    overdue = 0;
    expect(await m.registry.getSingleMetricAsString("game_rooms_overdue")).toContain("game_rooms_overdue 0");
    const without = createMetrics(gauges);
    expect(await without.registry.getSingleMetricAsString("game_rooms_overdue")).toContain("game_rooms_overdue 0");
  });
});
