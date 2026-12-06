// A new game with the same players (ADR 0123): the end screen's request, and the seat it gives.
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import type { PublicPlayer, RoomSnapshot } from "../src/protocol";
import { T } from "../src/copy";
import { inRematch, waitingForRematch } from "../src/rematch";
import { initialState, reducer, type Action, type Seat } from "../src/store";
import { fake, withoutPage } from "./fake-socket";

vi.mock("socket.io-client", async () => ({ io: (await import("./fake-socket")).fakeIo }));

beforeAll(withoutPage);
afterEach(() => fake.reset());

const player = (id: string, nickname = id): PublicPlayer => ({ id, nickname, score: 0, strikes: 0, eliminated: false, left: false, connected: true });

function room(over: Partial<RoomSnapshot> = {}): RoomSnapshot {
  return {
    code: "K7Q2MX",
    type: "private",
    phase: "ended",
    hostId: "p1",
    players: [player("p1", "דני"), player("p2", "רותי"), player("p3", "נועה")],
    round: 2,
    maxRounds: 2,
    letter: null,
    category: null,
    deadline: null,
    serverNow: Date.now(),
    voting: null,
    lastResults: null,
    winners: ["p1"],
    notice: null,
    rematch: null,
    ...over,
  };
}

const seat: Seat = { roomCode: "K7Q2MX", playerId: "p1", token: "t".repeat(32), nickname: "דני" };

async function connected() {
  const { GameConnection } = await import("../src/connection");
  const actions: Action[] = [];
  const seats: Array<Seat | null> = [];
  const conn = new GameConnection({ path: "/socket.io", dispatch: (a) => actions.push(a), onSeat: (s) => seats.push(s) });
  fake.replies["room:resume"] = () => ({ ok: true, token: "n".repeat(32), state: room() });
  await conn.start(seat);
  return { conn, actions, seats, state: () => actions.reduce(reducer, initialState) };
}

describe("a new game with the same players", () => {
  it("names who already moved, in the order they asked, from the ended room's players", () => {
    expect(waitingForRematch(room())).toEqual([]);
    expect(waitingForRematch(room({ rematch: { players: ["p3", "p1"] } }))).toEqual(["נועה", "דני"]);
    expect(waitingForRematch(room({ rematch: { players: ["p9"] } }))).toEqual([]); // not one of this room's
    const { rematch: _, ...before } = room(); // a game from before ADR 0123 sends no field
    expect(waitingForRematch(before)).toEqual([]);
  });

  it("says who is waiting as a Hebrew list", () => {
    expect(T.rematchWaiting(["דני"])).toBe("כבר מחכים שם: דני");
    expect(T.rematchWaiting(["דני", "רותי", "נועה"])).toBe("כבר מחכים שם: דני, רותי ונועה");
  });

  it("tags a player who moved as in the new game, in the final ranking", () => {
    const ended = room({ rematch: { players: ["p2"] } });
    expect(inRematch(ended, "p2")).toBe(true);
    expect(inRematch(ended, "p1")).toBe(false);
    expect(inRematch(room(), "p2")).toBe(false);
  });

  it("takes the seat in the new room, and keeps it, with the nickname the new room shows", async () => {
    const { conn, seats, state } = await connected();
    const next = room({ code: "M4X8PQ", phase: "lobby", hostId: "p2x", players: [player("p2x", "רותי"), player("p1x", "דני 2")], round: 0, winners: null });
    fake.replies["room:rematch"] = () => ({ ok: true, roomCode: "M4X8PQ", playerId: "p1x", token: "r".repeat(32), state: next });
    await conn.rematch();
    expect(fake.sent.at(-1)).toEqual({ event: "room:rematch", payload: {} });
    const taken: Seat = { roomCode: "M4X8PQ", playerId: "p1x", token: "r".repeat(32), nickname: "דני 2" };
    expect(seats.at(-1)).toEqual(taken); // kept for a reload
    expect(state().seat).toEqual(taken);
    expect(state().room?.code).toBe("M4X8PQ");
    expect(state().room?.phase).toBe("lobby");
    conn.close();
  });

  it("stays on the final ranking, with the reason, when the new game already started", async () => {
    const { conn, seats, state } = await connected();
    fake.replies["room:rematch"] = () => ({ ok: false, error: "already_started" });
    const before = seats.length;
    await conn.rematch();
    expect(seats.length).toBe(before);
    expect(state().seat?.roomCode).toBe("K7Q2MX");
    expect(state().room?.phase).toBe("ended");
    expect(state().error).toBe("already_started");
    conn.close();
  });
});
