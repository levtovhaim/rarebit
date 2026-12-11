// The notice while the connection is being restored (src/notice.ts). A game pod's drain moves the player to
// another pod after a random wait of up to 2 s, often far less: the notice must stay long enough to read,
// say when the player is back, stay for as long as the move takes, and never hide a later state.
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import type { GameConnection } from "../src/connection";
import { T } from "../src/copy";
import { NOTICE_MIN_MS, NoticeHold, type Notice } from "../src/notice";
import type { PublicPlayer, RoomSnapshot } from "../src/protocol";
import { noticeText, Reconnecting } from "../src/screens";
import { initialState, reducer, type Action, type Seat, type State } from "../src/store";
import { fake, withoutPage } from "./fake-socket";

vi.mock("socket.io-client", async () => ({ io: (await import("./fake-socket")).fakeIo }));

beforeAll(withoutPage);
beforeEach(() => {
  vi.useFakeTimers();
  // The reconnect's random wait at its shortest: the move is over at once, the case the notice flashed in.
  vi.spyOn(Math, "random").mockReturnValue(0);
});
afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  fake.reset();
});

const player = (id: string): PublicPlayer => ({ id, nickname: id, score: 0, strikes: 0, eliminated: false, left: false, connected: true });

function room(): RoomSnapshot {
  return {
    code: "K7Q2MX",
    type: "private",
    phase: "lobby",
    hostId: "p1",
    players: [player("p1"), player("p2")],
    round: 0,
    maxRounds: 2,
    letter: null,
    category: null,
    deadline: null,
    serverNow: Date.now(),
    voting: null,
    lastResults: null,
    winners: null,
    notice: null,
    rematch: null,
  };
}

const seat: Seat = { roomCode: "K7Q2MX", playerId: "p1", token: "t".repeat(32), nickname: "p1" };

/**
 * The page: actions through the reducer, and the notice worked out once per batch of actions dispatched in
 * one go, as React renders them (the reconnect's resumed, state and online come together).
 */
function page() {
  let state: State = initialState;
  let notice: Notice | null = null;
  const pending: Action[] = [];
  const hold = new NoticeHold((n) => (notice = n));
  const draw = () => {
    for (const a of pending.splice(0)) state = reducer(state, a);
    hold.update(state);
  };
  return {
    dispatch(a: Action) {
      if (pending.push(a) === 1) queueMicrotask(draw);
    },
    /** Dispatches actions as one batch, now. */
    act(...actions: Action[]) {
      pending.push(...actions);
      draw();
    },
    get state() {
      return state;
    },
    get notice() {
      return notice;
    },
  };
}

/** A page seated in a room's lobby, on the first socket. */
async function seated() {
  const { GameConnection } = await import("../src/connection");
  const p = page();
  const conn = new GameConnection({ path: "/socket.io", dispatch: (a) => p.dispatch(a), onSeat: () => {} });
  fake.replies["room:resume"] = () => ({ ok: true, token: "n".repeat(32), state: room(), myAnswer: null });
  const started = conn.start(seat);
  await vi.advanceTimersByTimeAsync(0); // the fake socket connects on the next tick
  await started;
  expect(p.state.connection).toBe("online");
  // A reload's resume shows no notice: the seat comes back with the connection.
  expect(p.notice).toBeNull();
  return { conn, p, first: fake.sockets[0]! };
}

const draining: Notice = { reason: "draining", back: false };
const drainDone: Notice = { reason: "draining", back: true };

describe("the notice after a game pod's drain", () => {
  it("stays NOTICE_MIN_MS when the move takes no time, saying the player is back once they are", async () => {
    const { conn, p, first } = await seated();
    first.fire("server:draining");
    const shownAt = Date.now();
    await Promise.resolve(); // drawn
    expect(p.notice).toEqual(draining);

    await vi.advanceTimersByTimeAsync(1);
    expect(fake.sockets, "moved to a new connection").toHaveLength(2);
    expect(p.state.connection).toBe("online");
    expect(p.notice, "still up once the move is over").toEqual(drainDone);

    await vi.advanceTimersByTimeAsync(shownAt + NOTICE_MIN_MS - 1 - Date.now());
    expect(p.notice).toEqual(drainDone);
    await vi.advanceTimersByTimeAsync(1);
    expect(p.notice, "gone after its minimum").toBeNull();
    conn.close();
  });

  it("stays for as long as the move takes, and goes once the player is back past its minimum", async () => {
    const { conn, p, first } = await seated();
    // Three refused handshakes: the move takes 1 + 2 + 4 s of the connection's backoff.
    fake.refusals.push("not ready", "not ready", "not ready");
    first.fire("server:draining");
    await vi.advanceTimersByTimeAsync(6_900);
    expect(p.state.connection).toBe("reconnecting");
    expect(p.notice).toEqual(draining);

    await vi.advanceTimersByTimeAsync(200);
    expect(fake.sockets).toHaveLength(5);
    expect(p.state.connection).toBe("online");
    expect(p.notice, "read for 7 s already: no more of it").toBeNull();
    conn.close();
  });
});

describe("a later state is never hidden behind the notice", () => {
  const reconnecting = (reason: "dropped" | "draining"): Action => ({ type: "reconnecting", reason });
  const online: Action = { type: "online" };
  const seatedAt: Action = { type: "seated", seat, room: room(), receivedAt: Date.now() };

  it("goes at once when the game refuses the seat: the screen that says so shows", () => {
    const p = page();
    p.act(seatedAt, online);
    p.act(reconnecting("draining"));
    p.act(online);
    expect(p.notice).toEqual(drainDone);
    p.act(reconnecting("dropped"), { type: "lost" }, online);
    expect(p.state.lost).toBe(true);
    expect(p.notice).toBeNull();
  });

  it("goes at once when the player leaves", () => {
    const p = page();
    p.act(seatedAt, online, reconnecting("draining"));
    p.act({ type: "left" });
    expect(p.notice).toBeNull();
  });

  it("shows a new reconnect at once, with a minimum of its own", async () => {
    const p = page();
    p.act(seatedAt, online, reconnecting("draining"));
    p.act(online);
    await vi.advanceTimersByTimeAsync(2_000);
    expect(p.notice).toEqual(drainDone);

    p.act(reconnecting("dropped"));
    const shownAt = Date.now();
    expect(p.notice).toEqual({ reason: "dropped", back: false });
    p.act(online);
    expect(p.notice).toEqual({ reason: "dropped", back: true });
    // Past the first notice's minimum, inside the second's.
    await vi.advanceTimersByTimeAsync(NOTICE_MIN_MS - 1);
    expect(p.notice).toEqual({ reason: "dropped", back: true });
    await vi.advanceTimersByTimeAsync(shownAt + NOTICE_MIN_MS - Date.now());
    expect(p.notice).toBeNull();
  });

  it("shows nothing for a player with no seat", () => {
    const p = page();
    p.act(reconnecting("dropped"), online);
    expect(p.notice).toBeNull();
  });
});

describe("the notice's text", () => {
  const notices: Notice[] = [
    { reason: "draining", back: false },
    { reason: "draining", back: true },
    { reason: "dropped", back: false },
    { reason: "dropped", back: true },
  ];

  it("says why the connection went, then that it's back, with its way out all along", () => {
    expect(notices.map(noticeText)).toEqual([T.serverSwitching, T.serverSwitched, T.reconnecting, T.reconnected]);
    expect(new Set(notices.map(noticeText)).size).toBe(4);
    for (const notice of notices) {
      const html = renderToStaticMarkup(
        createElement(Reconnecting, { state: initialState, conn: {} as GameConnection, askLeave: () => {}, notice }),
      );
      expect(html).toContain(`role="status"`);
      expect(html).toContain(noticeText(notice));
      expect(html).toContain(T.backHome);
    }
  });

  it("keeps about the same length once back, so the notice keeps its height", () => {
    for (const [live, back] of [
      [T.serverSwitching, T.serverSwitched],
      [T.reconnecting, T.reconnected],
    ]) {
      expect(Math.abs(back!.length - live!.length)).toBeLessThanOrEqual(2);
      expect(back).not.toMatch(/…$/);
    }
  });
});
