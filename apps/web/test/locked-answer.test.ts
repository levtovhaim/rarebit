// The answer locked in: shown as the game stored it, and shown again after a reload (ADR 0122).
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import type { Action, Seat } from "../src/store";
import { initialState, reducer } from "../src/store";
import { lockedAnswer, type PublicPlayer, type RoomSnapshot } from "../src/protocol";

// ---- a socket.io-client stand-in: replies come from `replies`, by event name ---------------------
type Handler = (...args: any[]) => void;
let replies: Record<string, (payload: any) => unknown> = {};
const sent: Array<{ event: string; payload: any }> = [];

class FakeSocket {
  connected = true;
  private handlers = new Map<string, Handler[]>();
  constructor() {
    setTimeout(() => this.fire("connect"), 0);
  }
  on(event: string, fn: Handler) {
    this.handlers.set(event, [...(this.handlers.get(event) ?? []), fn]);
    return this;
  }
  once(event: string, fn: Handler) {
    const wrapped: Handler = (...args) => {
      this.handlers.set(event, (this.handlers.get(event) ?? []).filter((h) => h !== wrapped));
      fn(...args);
    };
    return this.on(event, wrapped);
  }
  removeAllListeners(event?: string) {
    if (event) this.handlers.delete(event);
    else this.handlers.clear();
    return this;
  }
  disconnect() {
    this.connected = false;
    return this;
  }
  timeout() {
    return {
      emitWithAck: async (event: string, payload: any) => {
        sent.push({ event, payload });
        return replies[event]?.(payload) ?? { ok: false, error: "bad_request" };
      },
    };
  }
  private fire(event: string, ...args: unknown[]) {
    for (const h of this.handlers.get(event) ?? []) h(...args);
  }
}
vi.mock("socket.io-client", () => ({ io: () => new FakeSocket() }));

beforeAll(() => {
  // The connection listens for the page coming back into view; the tests run without a page.
  (globalThis as any).document = { visibilityState: "visible", addEventListener() {}, removeEventListener() {} };
});

afterEach(() => {
  replies = {};
  sent.length = 0;
});

const player = (id: string): PublicPlayer => ({ id, nickname: id, score: 0, strikes: 0, eliminated: false, left: false, connected: true });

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
    deadline: Date.now() + 15_000,
    serverNow: Date.now(),
    voting: null,
    lastResults: null,
    winners: null,
    notice: null,
    ...over,
  };
}

const seat: Seat = { roomCode: "K7Q2MX", playerId: "p1", token: "t".repeat(32), nickname: "p1" };

async function connected(start: Seat | null) {
  const { GameConnection } = await import("../src/connection");
  const actions: Action[] = [];
  const conn = new GameConnection({ path: "/socket.io", dispatch: (a) => actions.push(a), onSeat: () => {} });
  await conn.start(start);
  return { conn, actions, state: () => actions.reduce(reducer, initialState) };
}

describe("the answer locked in", () => {
  it.each([
    [{ round: 2, answer: "אוסטריה" }, { round: 2, answer: "אוסטריה" }],
    [null, null],
    [undefined, null],
    [{ round: 2, answer: "" }, null],
    [{ round: "2", answer: "אוסטריה" }, null],
    [{ round: 2 }, null],
    ["אוסטריה", null],
  ])("is read from a reply only when it is one: %j", (value, expected) => {
    expect(lockedAnswer(value)).toEqual(expected);
  });

  it("is the text the game stored, not the text typed", async () => {
    replies["room:resume"] = () => ({ ok: true, token: "n".repeat(32), state: room(), myAnswer: null });
    replies["answer:submit"] = () => ({ ok: true, answer: "ארץ ישראל" });
    const { conn, state } = await connected(seat);
    expect(await conn.answer(1, "ארץ   ישראל")).toBe(true);
    expect(sent.find((s) => s.event === "answer:submit")?.payload).toEqual({ round: 1, answer: "ארץ   ישראל" });
    expect(state().sent).toEqual({ round: 1, text: "ארץ ישראל" });
    conn.close();
  });

  it("falls back to the text sent when the game doesn't say (a game from before ADR 0122)", async () => {
    replies["room:resume"] = () => ({ ok: true, token: "n".repeat(32), state: room() });
    replies["answer:submit"] = () => ({ ok: true });
    const { conn, state } = await connected(seat);
    await conn.answer(1, "אוסטריה");
    expect(state().sent).toEqual({ round: 1, text: "אוסטריה" });
    conn.close();
  });

  it("shows again after a reload, from the resume's reply", async () => {
    replies["room:resume"] = () => ({ ok: true, token: "n".repeat(32), state: room(), myAnswer: { round: 1, answer: "אוסטריה" } });
    const { conn, actions, state } = await connected(seat);
    // The state first (a reloaded page has no room yet), then the answer for its round.
    const types = actions.map((a) => a.type);
    expect(types.indexOf("restored")).toBeGreaterThan(types.indexOf("state"));
    expect(state().sent).toEqual({ round: 1, text: "אוסטריה" });
    conn.close();
  });

  it("isn't shown for a round the screen isn't on", () => {
    let s = reducer(initialState, { type: "seated", seat, room: room({ round: 2 }), receivedAt: Date.now() });
    s = reducer(s, { type: "restored", round: 1, text: "אוסטריה" });
    expect(s.sent).toBeNull();
    s = reducer(s, { type: "restored", round: 2, text: "ארגנטינה" });
    expect(s.sent).toEqual({ round: 2, text: "ארגנטינה" });
    // A new round forgets it.
    s = reducer(s, { type: "state", room: room({ round: 3 }), receivedAt: Date.now() });
    expect(s.sent).toBeNull();
  });

  it("keeps the offer for the same answer when a resync hands it back", () => {
    let s = reducer(initialState, { type: "seated", seat, room: room(), receivedAt: Date.now() });
    s = reducer(s, { type: "answered", round: 1, text: "אוסטרליה" });
    s = reducer(s, { type: "suggested", round: 1, answer: "אוסטרליה", word: "אוסטריה" });
    s = reducer(s, { type: "restored", round: 1, text: "אוסטרליה" });
    expect(s.suggestion?.word).toBe("אוסטריה");
    // Another answer (sent from another tab) replaces it, and the offer with it.
    s = reducer(s, { type: "restored", round: 1, text: "ארגנטינה" });
    expect(s.sent?.text).toBe("ארגנטינה");
    expect(s.suggestion).toBeNull();
  });
});
