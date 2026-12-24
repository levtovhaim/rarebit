// Leaving a game in progress (ADR 0131): when it costs the seat, the ranking with those who left, and
// what the connection does: tells the game (again if the reply is lost, after a reconnect if one is under
// way), forgets the seat, and ignores the room from then on. When the game didn't say yes in time, the
// connection is replaced by one holding no seat, and nothing still on its way can touch the next seat.
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { costsTheSeat, lastPerson, ranking } from "../src/leave";
import type { PublicPlayer, RoomSnapshot } from "../src/protocol";
import { screenOf } from "../src/screen";
import { initialState, reducer, type Action, type Seat } from "../src/store";
import { fake, withoutPage } from "./fake-socket";

vi.mock("socket.io-client", async () => ({ io: (await import("./fake-socket")).fakeIo }));

beforeAll(withoutPage);
beforeEach(() => {
  vi.useFakeTimers();
  // The reconnect's random wait at its longest (just under 2 s).
  vi.spyOn(Math, "random").mockReturnValue(0.999);
});
afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  fake.reset();
});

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
    phase: "round",
    hostId: "p1",
    players: [player("p1"), player("p2")],
    round: 1,
    maxRounds: 3,
    letter: "א",
    category: { id: "country", name: "ארץ" },
    deadline: Date.now() + 60_000,
    serverNow: Date.now(),
    voting: null,
    lastResults: null,
    winners: null,
    notice: null,
    rematch: null,
    ...over,
  };
}

const seat: Seat = { roomCode: "K7Q2MX", playerId: "p1", token: "t".repeat(32), nickname: "p1" };

/** Seated in a running round, on the first socket. */
async function connected() {
  const { GameConnection } = await import("../src/connection");
  const actions: Action[] = [];
  const seats: Array<Seat | null> = [];
  const conn = new GameConnection({ path: "/socket.io", dispatch: (a) => actions.push(a), onSeat: (s) => seats.push(s) });
  fake.replies["room:resume"] = () => ({ ok: true, token: "n".repeat(32), state: room(), myAnswer: null });
  const started = conn.start(seat);
  await vi.advanceTimersByTimeAsync(0); // the fake socket connects on the next tick
  await started;
  return { conn, actions, seats, first: fake.sockets[0]!, state: () => actions.reduce(reducer, initialState) };
}

const leaves = () => fake.sent.filter((s) => s.event === "room:leave").length;
const never = () => new Promise(() => {});

describe("when leaving costs the seat", () => {
  it.each([
    { name: "in the lobby", over: { phase: "lobby", round: 0 }, costs: false },
    { name: "in a quick-play countdown", over: { phase: "countdown", round: 0 }, costs: false },
    { name: "in a round", over: { phase: "round", round: 1 }, costs: true },
    { name: "in the vote", over: { phase: "voting", round: 2 }, costs: true },
    { name: "in the results, the last round's too", over: { phase: "results", round: 3 }, costs: true },
    { name: "in the final ranking", over: { phase: "ended", round: 3 }, costs: false },
  ] as const)("$name: $costs", ({ over, costs }) => {
    expect(costsTheSeat(room(over))).toBe(costs);
  });

  it("not without a room", () => {
    expect(costsTheSeat(null)).toBe(false);
  });
});

describe("the last person in the room", () => {
  it("is the one with only bots or people who left beside them", () => {
    const bots = [player("me"), player("b1", { bot: true }), player("b2", { bot: true })];
    expect(lastPerson({ players: bots }, "me")).toBe(true);
    expect(lastPerson({ players: [player("me"), player("p2", { left: true })] }, "me")).toBe(true);
    expect(lastPerson({ players: [...bots, player("p2")] }, "me")).toBe(false);
    // Out of the game but still in the room: still a person the game plays on for.
    expect(lastPerson({ players: [player("me"), player("p2", { eliminated: true })] }, "me")).toBe(false);
  });
});

describe("the ranking", () => {
  it("puts those who left after everyone who stayed, each part by score, strikes, then name", () => {
    const ranked = ranking([
      player("נועה", { score: 40, left: true }),
      player("רותי", { score: 20 }),
      player("דני", { score: 30, strikes: 3, eliminated: true }),
      player("אבי", { score: 20, strikes: 1 }),
      player("גל", { score: 5, left: true }),
      player("בת", { score: 20 }),
    ]);
    expect(ranked.map((p) => p.nickname)).toEqual(["דני", "בת", "רותי", "אבי", "נועה", "גל"]);
  });
});

describe("leaving, on the connection", () => {
  it("tells the game, forgets the seat and goes home", async () => {
    const { conn, seats, state } = await connected();
    fake.replies["room:leave"] = () => ({ ok: true });
    await conn.leave();
    expect(fake.sent.at(-1)).toEqual({ event: "room:leave", payload: {} });
    expect(seats.at(-1)).toBeNull(); // a reload goes home
    expect(screenOf(state())).toBe("home");
    conn.close();
  });

  it("ignores the room's broadcasts that still arrive afterwards", async () => {
    const { conn, first, state } = await connected();
    fake.replies["room:leave"] = () => ({ ok: true });
    await conn.leave();
    first.fire("room:state", room({ round: 2 }));
    expect(state().room).toBeNull();
    expect(screenOf(state())).toBe("home");
    conn.close();
  });

  it("goes home after 5 s without a reply, on a new connection holding no seat, and never sends it again", async () => {
    const { conn, first, state } = await connected();
    fake.replies["room:leave"] = never;
    let done = false;
    void conn.leave().then(() => (done = true));
    await vi.advanceTimersByTimeAsync(4900);
    expect(done).toBe(false);
    await vi.advanceTimersByTimeAsync(100);
    expect(done).toBe(true);
    expect(screenOf(state())).toBe("home");
    await vi.advanceTimersByTimeAsync(0);
    // The game holds the seat as a disconnected one, as after closing the tab; a seat taken next is on
    // a connection no late leave can reach.
    expect(first.connected).toBe(false);
    expect(fake.sockets).toHaveLength(2);
    expect(state().connection).toBe("online");
    fake.replies["room:leave"] = () => ({ ok: true });
    await vi.advanceTimersByTimeAsync(10_000); // past the first send's timeout, and any resend
    expect(leaves()).toBe(1);
    expect(fake.sockets[1]!.events).toEqual([]);
    conn.close();
  });

  it("goes home on an error reply too, on a new connection; on not_in_room, keeping this one", async () => {
    const a = await connected();
    fake.replies["room:leave"] = () => ({ ok: false, error: "unavailable" });
    await a.conn.leave();
    await vi.advanceTimersByTimeAsync(0);
    expect(screenOf(a.state())).toBe("home");
    expect(a.first.connected).toBe(false);
    expect(fake.sockets).toHaveLength(2);
    a.conn.close();

    fake.reset();
    const b = await connected();
    fake.replies["room:leave"] = () => ({ ok: false, error: "not_in_room" });
    await b.conn.leave();
    await vi.advanceTimersByTimeAsync(0);
    expect(screenOf(b.state())).toBe("home");
    expect(b.first.connected).toBe(true);
    expect(fake.sockets).toHaveLength(1);
    b.conn.close();
  });

  it.each([
    { name: "a seat resumed after leaving went home is dropped, and not shown", reply: { ok: true, token: "n".repeat(32) }, sockets: 3 },
    { name: "a resume refused after leaving went home doesn't say the room is lost", reply: { ok: false, error: "bad_token" }, sockets: 2 },
  ])("$name", async ({ reply, sockets }) => {
    const { conn, first, actions, state } = await connected();
    // The resume's reply comes late: after leave() gave up waiting for it (2 s of random wait, then 3.5 s).
    fake.replies["room:resume"] = () => new Promise((r) => setTimeout(() => r({ ...reply, state: room(), myAnswer: null }), 3500));
    first.connected = false;
    first.fire("disconnect", "transport close");
    const before = actions.length;
    const left = conn.leave();
    await vi.advanceTimersByTimeAsync(5000);
    await left;
    expect(screenOf(state())).toBe("home");
    await vi.advanceTimersByTimeAsync(1000);
    const after = actions.slice(before).map((a) => a.type);
    expect(after).not.toContain("resumed");
    expect(after).not.toContain("lost");
    expect(screenOf(state())).toBe("home");
    expect(state().connection).toBe("online");
    expect(fake.sockets).toHaveLength(sockets);
    expect(fake.sockets[1]!.events).toEqual(["room:resume"]); // no leave reached the seat taken back
    expect(fake.sockets[1]!.connected).toBe(sockets === 2);
    expect(fake.sockets.at(-1)!.events).toEqual(sockets === 2 ? ["room:resume"] : []);
    conn.close();
  });

  it("on a dropped connection, waits for the seat to be resumed and leaves from there", async () => {
    const { conn, first, seats, state } = await connected();
    fake.replies["room:leave"] = () => ({ ok: true });
    first.connected = false;
    first.fire("disconnect", "transport close");
    const left = conn.leave();
    await vi.advanceTimersByTimeAsync(2500); // the longest random wait, then the resume
    await left;
    expect(fake.sockets).toHaveLength(2);
    expect(fake.sockets[1]!.events).toEqual(["room:resume", "room:leave"]);
    expect(first.events).toEqual(["room:resume"]); // nothing went out on the dead connection
    expect(seats.at(-1)).toBeNull();
    expect(screenOf(state())).toBe("home");
    conn.close();
  });
});

describe("a vote on an answer whose author left", () => {
  it("says nothing: the answer left the vote with them", async () => {
    const { conn, actions } = await connected();
    fake.replies["vote:cast"] = () => ({ ok: false, error: "not_found" });
    const before = actions.length;
    await conn.vote(1, "p2", true);
    expect(actions.slice(before)).toEqual([]);
    fake.replies["vote:cast"] = () => ({ ok: false, error: "not_allowed" });
    await conn.vote(1, "p2", true);
    expect(actions.at(-1)).toEqual({ type: "error", code: "not_allowed" });
    conn.close();
  });

  it("says that the vote is over when it just ended, not that an answer came too late", async () => {
    const { conn, actions } = await connected();
    fake.replies["vote:cast"] = () => ({ ok: false, error: "too_late" });
    await conn.vote(1, "p2", true);
    expect(actions.at(-1)).toEqual({ type: "error", code: "not_voting" });
    conn.close();
  });
});
