// A new game with the same players (ADR 0123): the first to ask opens a private room and hosts it, the
// others join it, and asking twice or at once from two pods ends in one room.
import { describe, expect, it } from "vitest";
import { tokenHash } from "../src/ids.js";
import type { Room } from "../src/room.js";
import { snapshot } from "../src/room.js";
import { engineHarness, privateRoom } from "./engine-harness.js";

/** A private game of one round, played to its end. */
async function endedGame(env: Record<string, string> = {}) {
  const h = engineHarness({ MAX_ROUNDS: "1", ...env });
  const { code, host, guest } = await privateRoom(h);
  await h.engine.start(code, host.player.id);
  await h.next(code); // round 1
  await h.engine.answer(code, host.player.id, 1, "אוסטריה");
  let room = await h.next(code);
  // The end may come after the last results' pause (ADR 0121) or with them: play on to it.
  while (room.phase !== "ended") room = await h.next(code);
  return { h, code, host: host.player.id, guest: guest.player.id };
}

const rooms = (h: ReturnType<typeof engineHarness>) => [...h.store.rooms.values()].map((raw) => JSON.parse(raw) as Room);

describe("a new game with the same players", () => {
  it("is opened by the first to ask, who hosts it; the next joins it, and the ended room shows who moved", async () => {
    const { h, code, host, guest } = await endedGame();
    const first = await h.engine.rematch(code, host, "conn-host-2");
    expect(first.room).toMatchObject({ type: "private", phase: "lobby", hostId: first.player.id });
    expect(first.player.nickname).toBe("דני");
    expect(first.room.code).not.toBe(code);
    expect(await h.store.tokenHash(first.room.code, first.player.id)).toBe(tokenHash(first.token));

    let ended = await h.room(code);
    expect(ended.phase).toBe("ended");
    expect(snapshot(ended, h.now()).rematch).toEqual({ players: [host] });
    // Still in the final ranking, disconnected from it, not gone from it.
    expect(ended.players.find((p) => p.id === host)).toMatchObject({ left: false, connected: false, conn: null });

    const second = await h.engine.rematch(code, guest, "conn-guest-2");
    expect(second.room.code).toBe(first.room.code);
    expect(second.room.players.map((p) => p.nickname)).toEqual(["דני", "רותי"]);
    ended = await h.room(code);
    expect(snapshot(ended, h.now()).rematch).toEqual({ players: [host, guest] });

    // The new room is an ordinary private room: its host starts it with the players who came.
    await h.engine.start(first.room.code, first.player.id);
    expect((await h.room(first.room.code)).phase).toBe("countdown");
    expect(h.events.filter((e) => e.room === code && e.event === "room:state").length).toBeGreaterThanOrEqual(2);
  });

  it("gives the same seat with a new token when asked again (a lost acknowledgement, another tab)", async () => {
    const { h, code, host } = await endedGame();
    const first = await h.engine.rematch(code, host, "conn-a");
    const again = await h.engine.rematch(code, host, "conn-b");
    expect(again.room.code).toBe(first.room.code);
    expect(again.player.id).toBe(first.player.id);
    expect(again.token).not.toBe(first.token);
    expect(await h.store.tokenHash(first.room.code, first.player.id)).toBe(tokenHash(again.token));
    expect((await h.room(first.room.code)).players).toHaveLength(1);
    expect(rooms(h).filter((r) => r.code !== code)).toHaveLength(1);
  });

  it("ends in one room when two players ask at once", async () => {
    const { h, code, host, guest } = await endedGame();
    // Both read the ended room before either writes (as on two pods), so both open a room.
    const getRoom = h.store.getRoom.bind(h.store);
    let arrived = 0;
    let release!: () => void;
    const barrier = new Promise<void>((r) => (release = r));
    h.store.getRoom = async (c: string) => {
      const room = await getRoom(c);
      if (c === code && arrived < 2 && ++arrived === 2) release();
      if (c === code && arrived <= 2) await barrier;
      return room;
    };
    const createRoom = h.store.createRoom.bind(h.store);
    let opened = 0;
    h.store.createRoom = async (...args) => {
      opened++;
      return createRoom(...args);
    };

    const [a, b] = await Promise.all([h.engine.rematch(code, host, "conn-a"), h.engine.rematch(code, guest, "conn-b")]);
    expect(opened, "both opened a room").toBe(2);
    expect(a.room.code).toBe(b.room.code);
    const next = await h.room(a.room.code);
    expect(next.players.map((p) => p.id).sort()).toEqual([a.player.id, b.player.id].sort());
    // The room that lost the race was given back.
    expect(rooms(h).map((r) => r.code).sort()).toEqual([code, a.room.code].sort());
    expect((await h.room(code)).rematch).toMatchObject({ code: a.room.code });
  });

  it("is refused before the game ends, to a player who left it, and for a room that's gone", async () => {
    const h = engineHarness({ MAX_ROUNDS: "2" });
    const { code, host, guest } = await privateRoom(h);
    await expect(h.engine.rematch(code, host.player.id, "c")).rejects.toMatchObject({ code: "not_allowed" });
    await h.engine.start(code, host.player.id);
    await h.next(code);
    await expect(h.engine.rematch(code, host.player.id, "c")).rejects.toMatchObject({ code: "not_allowed" });

    const ended = await endedGame();
    await ended.h.engine.leave(ended.code, ended.guest);
    await expect(ended.h.engine.rematch(ended.code, ended.guest, "c")).rejects.toMatchObject({ code: "not_in_room" });
    await expect(ended.h.engine.rematch("ZZZZZZ", ended.host, "c")).rejects.toMatchObject({ code: "not_found" });
    void guest;
  });

  it("is too late once the new game started", async () => {
    const { h, code, host, guest } = await endedGame();
    const first = await h.engine.rematch(code, host, "conn-a");
    // Someone else joins by the new room's code, and the host starts without waiting.
    await h.engine.joinPrivate(first.room.code, "נועה", "conn-c");
    await h.engine.start(first.room.code, first.player.id);
    await expect(h.engine.rematch(code, guest, "conn-b")).rejects.toMatchObject({ code: "already_started" });
    expect(snapshot(await h.room(code), h.now()).rematch).toEqual({ players: [host] });
  });

  it("opens another room when everyone left the first one's lobby", async () => {
    const { h, code, host, guest } = await endedGame();
    const first = await h.engine.rematch(code, host, "conn-a");
    await h.engine.leave(first.room.code, first.player.id); // the only player: the room is deleted
    expect(await h.store.getRoom(first.room.code)).toBeNull();

    const second = await h.engine.rematch(code, guest, "conn-b");
    expect(second.room.code).not.toBe(first.room.code);
    expect(second.room.hostId).toBe(second.player.id);
    expect(snapshot(await h.room(code), h.now()).rematch).toEqual({ players: [guest] });
  });

  it("gives a new seat to a player who moved, then left the new room's lobby, and asks again", async () => {
    const { h, code, host, guest } = await endedGame();
    const first = await h.engine.rematch(code, host, "conn-a");
    const moved = await h.engine.rematch(code, guest, "conn-b");
    await h.engine.leave(first.room.code, moved.player.id); // before the game: gone from the room
    const again = await h.engine.rematch(code, guest, "conn-b2");
    expect(again.room.code).toBe(first.room.code);
    expect(again.player.id).not.toBe(moved.player.id);
    expect((await h.room(first.room.code)).players.map((p) => p.id)).toEqual([first.player.id, again.player.id]);
    expect((await h.room(code)).rematch?.moved).toEqual({ [host]: first.player.id, [guest]: again.player.id });
  });

  it("numbers a nickname someone else took in the new room", async () => {
    const { h, code, host, guest } = await endedGame();
    const first = await h.engine.rematch(code, host, "conn-a");
    await h.engine.joinPrivate(first.room.code, "רותי", "conn-c"); // joined by the code, with the guest's name
    const second = await h.engine.rematch(code, guest, "conn-b");
    expect(second.player.nickname).toBe("רותי 2");
  });

  it("turns a quick-play game into a private room, hosted by the first to ask", async () => {
    const h = engineHarness({ MAX_ROUNDS: "1", QUICKPLAY_MIN_PLAYERS: "2", QUICKPLAY_COUNTDOWN_SECONDS: "0" });
    const a = await h.engine.joinQuickplay("דני", "conn-a");
    const b = await h.engine.joinQuickplay("רותי", "conn-b");
    expect(b.room.code).toBe(a.room.code);
    let room = await h.room(a.room.code);
    while (room.phase !== "ended") room = await h.next(a.room.code);

    const first = await h.engine.rematch(a.room.code, b.player.id, "conn-b2");
    expect(first.room).toMatchObject({ type: "private", phase: "lobby", hostId: first.player.id });
    const second = await h.engine.rematch(a.room.code, a.player.id, "conn-a2");
    expect(second.room.code).toBe(first.room.code);
    // Quick play itself doesn't send new players to it.
    expect(await h.store.openQuickplayRoom()).not.toBe(first.room.code);
  });
});
