// A handshake the game refuses with a reason (too many from this network, ADR 0130): the player sees why, in
// Hebrew, while the connection keeps trying, and the note goes once it's back.
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { ERRORS, errorText } from "../src/copy";
import type { Action } from "../src/store";
import { fake, withoutPage } from "./fake-socket";

vi.mock("socket.io-client", async () => ({ io: (await import("./fake-socket")).fakeIo }));

beforeAll(withoutPage);
beforeEach(() => vi.useFakeTimers());
afterEach(() => {
  vi.useRealTimers();
  fake.reset();
});

async function start() {
  const { GameConnection } = await import("../src/connection");
  const actions: Action[] = [];
  const conn = new GameConnection({ path: "/socket.io", dispatch: (a) => actions.push(a), onSeat: () => {} });
  const started = conn.start(null);
  return { conn, actions, started };
}

describe("a refused handshake", () => {
  it.each(["too_many_attempts", "too_many_connections"])("shows %s, keeps trying, and clears it once connected", async (code) => {
    fake.refusals.push(code, code);
    const { conn, actions, started } = await start();
    await vi.advanceTimersByTimeAsync(10_000); // two refusals, their backoff, then a connection
    await started;
    expect(fake.sockets).toHaveLength(3);
    const shown = actions.filter((a) => a.type === "error" || a.type === "clearError");
    expect(shown).toEqual([{ type: "error", code }, { type: "error", code }, { type: "clearError" }]);
    expect(actions.at(-1)).toEqual({ type: "online" });
    conn.close();
  });

  it("shows nothing for a refusal without a reason the player can act on", async () => {
    fake.refusals.push("not ready");
    const { conn, actions, started } = await start();
    await vi.advanceTimersByTimeAsync(5_000);
    await started;
    expect(actions.some((a) => a.type === "error" || a.type === "clearError")).toBe(false);
    conn.close();
  });
});

describe("the limits' error codes", () => {
  it.each(["too_many_attempts", "too_many_joins", "too_many_rooms", "too_many_connections"])("%s has its own Hebrew text", (code) => {
    expect(ERRORS[code]).toMatch(/[א-ת]/);
    expect(errorText(code)).not.toBe(errorText("unavailable"));
  });
});
