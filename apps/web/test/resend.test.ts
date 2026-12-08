// An answer whose connection drops before its reply is resent as soon as the next connection is back,
// not when its 6 s timeout runs out (#287); on a live connection the timeout still applies.
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import type { PublicPlayer, RoomSnapshot } from "../src/protocol";
import type { Action, Seat } from "../src/store";
import { fake, withoutPage, type FakeSocket } from "./fake-socket";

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

const player = (id: string): PublicPlayer => ({ id, nickname: id, score: 0, strikes: 0, eliminated: false, left: false, connected: true });

function room(): RoomSnapshot {
  return {
    code: "K7Q2MX",
    type: "private",
    phase: "round",
    hostId: "p1",
    players: [player("p1"), player("p2")],
    round: 1,
    maxRounds: 2,
    letter: "א",
    category: { id: "country", name: "ארץ" },
    deadline: Date.now() + 60_000,
    serverNow: Date.now(),
    voting: null,
    lastResults: null,
    winners: null,
    notice: null,
    rematch: null,
  };
}

const seat: Seat = { roomCode: "K7Q2MX", playerId: "p1", token: "t".repeat(32), nickname: "p1" };

/** Seated in a running round, on the first socket. */
async function connected() {
  const { GameConnection } = await import("../src/connection");
  const actions: Action[] = [];
  const conn = new GameConnection({ path: "/socket.io", dispatch: (a) => actions.push(a), onSeat: () => {} });
  fake.replies["room:resume"] = () => ({ ok: true, token: "n".repeat(32), state: room(), myAnswer: null });
  const started = conn.start(seat);
  await vi.advanceTimersByTimeAsync(0); // the fake socket connects on the next tick
  await started;
  expect(fake.sockets).toHaveLength(1);
  return { conn, actions, first: fake.sockets[0]! };
}

const answers = (socket: FakeSocket) => socket.events.filter((e) => e === "answer:submit").length;
const never = () => new Promise(() => {});
const stored = (p: { answer: string }) => ({ ok: true, answer: p.answer });

describe("an answer and its reply", () => {
  it("is resent on the new connection right after it's back, when the one it went out on drops first", async () => {
    const { conn, actions, first } = await connected();
    fake.replies["answer:submit"] = never; // held on a dead connection: no reply, ever
    const result = conn.answer(1, "אביב");
    await vi.advanceTimersByTimeAsync(0);
    expect(answers(first)).toBe(1);

    fake.replies["answer:submit"] = stored;
    first.connected = false;
    first.fire("disconnect", "ping timeout");
    // The longest random wait (2 s) and the resume: well before the 6 s timeout.
    await vi.advanceTimersByTimeAsync(2500);
    expect(fake.sockets).toHaveLength(2);
    const second = fake.sockets[1]!;
    expect(second.events).toEqual(["room:resume", "answer:submit"]);
    expect(answers(first)).toBe(1);
    expect(actions).toContainEqual({ type: "answered", round: 1, text: "אביב" });
    expect(await result).toBe(true);
    conn.close();
  });

  it("waits out 6 s on a live connection that doesn't reply, then sends it once more", async () => {
    const { conn, actions, first } = await connected();
    fake.replies["answer:submit"] = never;
    const result = conn.answer(1, "אביב");
    await vi.advanceTimersByTimeAsync(5900);
    expect(answers(first)).toBe(1);
    await vi.advanceTimersByTimeAsync(100 + 300); // the timeout, then call()'s 300 ms pause
    expect(answers(first)).toBe(2);
    await vi.advanceTimersByTimeAsync(6000);
    expect(await result).toBe(false);
    expect(actions.at(-1)).toEqual({ type: "error", code: "unavailable" });
    expect(answers(first)).toBe(2); // once more, not again
    expect(fake.sockets).toHaveLength(1); // the connection stayed up
    conn.close();
  });

  it("isn't resent when the reply comes, even if the connection drops afterwards", async () => {
    const { conn, actions, first } = await connected();
    fake.replies["answer:submit"] = (p: { answer: string }) => new Promise((r) => setTimeout(() => r(stored(p)), 2000));
    const result = conn.answer(1, "אביב");
    await vi.advanceTimersByTimeAsync(2000);
    expect(await result).toBe(true);
    expect(actions).toContainEqual({ type: "answered", round: 1, text: "אביב" });

    first.connected = false;
    first.fire("disconnect", "transport close");
    await vi.advanceTimersByTimeAsync(10_000);
    expect(fake.sockets).toHaveLength(2);
    expect(answers(first)).toBe(1);
    expect(fake.sockets[1]!.events).toEqual(["room:resume"]);
    conn.close();
  });
});
