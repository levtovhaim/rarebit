// The drain's first step (ADR 0149): which connections moveSeatless tells to move. The rest of the drain,
// the replies before the move included, is in the integration test ("drains: …").
import type { Server } from "socket.io";
import { describe, expect, it } from "vitest";
import { moveSeatless } from "../src/socket.js";

function fakeServer(datas: Record<string, unknown>[]) {
  const sent: number[] = [];
  const sockets = new Map(
    datas.map((data, i) => [String(i), { data, emit: (event: string) => (event === "server:draining" ? sent.push(i) : undefined) }]),
  );
  const io = { of: (ns: string) => (ns === "/" ? { sockets } : undefined) } as unknown as Server;
  return { io, sent, datas };
}

describe("moveSeatless", () => {
  it("tells connections without a seat to move, once, and leaves seated and busy ones alone", () => {
    const { io, sent, datas } = fakeServer([
      {}, // home screen
      { roomCode: "ABCD", playerId: "p1" }, // in a room: moves when the drain delay ends
      { busy: 1 }, // a request of its own still to be answered: moves after that reply
      { busy: 0 }, // its requests all answered
      { moved: true }, // already told
    ]);
    expect(moveSeatless(io)).toBe(2);
    expect(sent).toEqual([0, 3]);
    expect(datas[0]).toMatchObject({ moved: true });
    expect(datas[2]).not.toHaveProperty("moved");

    // Told once: a second pass sends nothing new.
    expect(moveSeatless(io)).toBe(0);
    expect(sent).toEqual([0, 3]);
  });
});
