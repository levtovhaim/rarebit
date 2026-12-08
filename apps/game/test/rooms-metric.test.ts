// game_rooms_created_total: one count per room opened, by type (private or public, as in
// game_rooms_active); joining a room that exists counts nothing.
import { describe, expect, it } from "vitest";
import { engineHarness } from "./engine-harness.js";

async function created(h: ReturnType<typeof engineHarness>) {
  const values = (await h.metrics.roomsCreatedTotal.get()).values;
  const of = (type: string) => values.find((v) => v.labels.type === type)?.value;
  return { private: of("private"), public: of("public") };
}

describe("game_rooms_created_total", () => {
  it("has both types at 0 before any room", async () => {
    const h = engineHarness();
    expect(await created(h)).toEqual({ private: 0, public: 0 });
    const text = await h.metrics.registry.getSingleMetricAsString("game_rooms_created_total");
    expect(text).toContain('game_rooms_created_total{type="private"} 0');
    expect(text).toContain('game_rooms_created_total{type="public"} 0');
  });

  it("counts a private room when it's created, not when someone joins it", async () => {
    const h = engineHarness();
    const host = await h.engine.createPrivate("דני", "conn-host");
    await h.engine.joinPrivate(host.room.code, "רותי", "conn-guest");
    expect(await created(h)).toEqual({ private: 1, public: 0 });
    await h.engine.createPrivate("יעל", "conn-other");
    expect(await created(h)).toEqual({ private: 2, public: 0 });
  });

  it("counts a quick-play room when it opens, not when the next player joins it", async () => {
    const h = engineHarness();
    const first = await h.engine.joinQuickplay("דני", "conn-a");
    const second = await h.engine.joinQuickplay("רותי", "conn-b");
    expect(second.room.code).toBe(first.room.code);
    expect(await created(h)).toEqual({ private: 0, public: 1 });
  });
});
