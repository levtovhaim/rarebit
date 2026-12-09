// Mute and report (ADR 0134): who the page hides and has reported, per room; what each screen shows of a
// muted player; where the ⋯ control appears; and what the connection sends and dispatches.
import { createElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import type { GameConnection } from "../src/connection";
import { ERRORS, T, errorText } from "../src/copy";
import { canModerate, forRoom, isMuted, isReported, noModeration, shownAnswer, shownName } from "../src/moderation";
import type { PublicPlayer, ResultLine, RoomSnapshot } from "../src/protocol";
import { waitingForRematch } from "../src/rematch";
import { End, Lobby, Results, Vote } from "../src/screens";
import { loadModeration, saveModeration } from "../src/session";
import { initialState, reducer, type Action, type Seat, type State } from "../src/store";
import { fake, withoutPage } from "./fake-socket";

vi.mock("socket.io-client", async () => ({ io: (await import("./fake-socket")).fakeIo }));

const saved = { location: (globalThis as { location?: unknown }).location };
beforeAll(() => {
  withoutPage();
  // The lobby builds the join link from the page's address.
  (globalThis as { location?: unknown }).location = { origin: "https://rarebit.example", pathname: "/", search: "" };
});
afterAll(() => {
  (globalThis as { location?: unknown }).location = saved.location;
});
afterEach(() => {
  vi.useRealTimers();
  fake.reset();
});

const player = (id: string, nickname: string, over: Partial<PublicPlayer> = {}): PublicPlayer => ({
  id,
  nickname,
  score: 0,
  strikes: 0,
  eliminated: false,
  left: false,
  connected: true,
  ...over,
});
const me = player("p1", "דני");
const rude = player("p2", "גסגס");
const other = player("p3", "רותי");
const bot = player("b1", "שועל המילים", { bot: true });

function room(over: Partial<RoomSnapshot> = {}): RoomSnapshot {
  return {
    code: "K7Q2MX",
    type: "private",
    phase: "lobby",
    hostId: "p1",
    players: [me, rude, other, bot],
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
    ...over,
  };
}

const seat: Seat = { roomCode: "K7Q2MX", playerId: "p1", token: "t".repeat(32), nickname: "דני" };
const seated = (over: Partial<RoomSnapshot> = {}): State =>
  reducer({ ...initialState, connection: "online" }, { type: "seated", seat, room: room(over), receivedAt: Date.now() });
const run = (state: State, ...actions: Action[]) => actions.reduce(reducer, state);
const mute = (playerId: string, muted = true): Action => ({ type: "muted", playerId, muted });

function render(screen: (props: { state: State; conn: GameConnection; askLeave: () => void }) => ReactNode, state: State): string {
  return renderToStaticMarkup(createElement(screen, { state, conn: {} as GameConnection, askLeave: () => {} }));
}

const line = (p: PublicPlayer, answer: string): ResultLine => ({ playerId: p.id, nickname: p.nickname, answer, verdict: "valid", final: "valid", points: 10, strike: false });

describe("the lists, per room", () => {
  it("keeps a room's lists for that room and starts them over for another", () => {
    const m = { room: "AAAAAA", muted: ["p2"], reported: ["p3"] };
    expect(forRoom(m, "AAAAAA")).toBe(m);
    expect(forRoom(m, "BBBBBB")).toEqual({ room: "BBBBBB", muted: [], reported: [] });
    expect(forRoom(noModeration, "AAAAAA")).toEqual({ room: "AAAAAA", muted: [], reported: [] });
  });

  it("mutes and unmutes, once per player", () => {
    let s = run(seated(), mute("p2"), mute("p2"));
    expect(s.moderation.muted).toEqual(["p2"]);
    expect(isMuted(s, "p2")).toBe(true);
    expect(isMuted(s, "p3")).toBe(false);
    s = run(s, mute("p3"), mute("p2", false));
    expect(s.moderation.muted).toEqual(["p3"]);
    expect(isMuted(s, "p2")).toBe(false);
  });

  it("remembers a report once and clears the error the attempt may have left", () => {
    let s = run(seated(), { type: "error", code: "busy" }, { type: "reported", playerId: "p2" });
    expect(s.error).toBeNull();
    expect(isReported(s, "p2")).toBe(true);
    const again = reducer(s, { type: "reported", playerId: "p2" });
    expect(again).toBe(s);
    s = reducer(s, { type: "reported", playerId: "p3" });
    expect(s.moderation.reported).toEqual(["p2", "p3"]);
  });

  it("does nothing without a seat", () => {
    const s = { ...initialState, connection: "online" as const };
    expect(reducer(s, mute("p2"))).toBe(s);
    expect(reducer(s, { type: "reported", playerId: "p2" })).toBe(s);
  });

  it("keeps the lists across a resume to the same room, and drops them in a new room or after leaving", () => {
    const s = run(seated(), mute("p2"), { type: "reported", playerId: "p3" });
    const resumed = reducer(s, { type: "seated", seat: { ...seat, token: "n".repeat(32) }, room: room(), receivedAt: Date.now() });
    expect(resumed.moderation).toEqual({ room: "K7Q2MX", muted: ["p2"], reported: ["p3"] });
    const rematch = reducer(s, { type: "seated", seat: { ...seat, roomCode: "Q4W8ZP" }, room: room({ code: "Q4W8ZP" }), receivedAt: Date.now() });
    expect(rematch.moderation).toEqual({ room: "Q4W8ZP", muted: [], reported: [] });
    expect(isMuted(rematch, "p2")).toBe(false);
    expect(reducer(s, { type: "left" }).moderation).toEqual(noModeration);
  });

  it("applies a room's lists only while seated in that room", () => {
    const s = run(seated(), mute("p2"), { type: "reported", playerId: "p2" });
    const elsewhere = { ...s, seat: { ...seat, roomCode: "Q4W8ZP" } };
    expect(isMuted(elsewhere, "p2")).toBe(false);
    expect(isReported(elsewhere, "p2")).toBe(false);
  });
});

describe("what a muted player looks like", () => {
  it("hides the name and a written answer, and leaves an empty answer empty", () => {
    const s = run(seated(), mute("p2"));
    expect(shownName(s, "p2", "גסגס")).toBe(T.mutedName);
    expect(shownAnswer(s, "p2", "מילה")).toBe(T.hiddenAnswer);
    expect(shownAnswer(s, "p2", "")).toBe("");
    expect(shownName(s, "p3", "רותי")).toBe("רותי");
    expect(shownAnswer(s, "p3", "מילה")).toBe("מילה");
  });

  it("offers the actions on other people only: not on you, not on a bot", () => {
    const s = seated();
    expect(canModerate(s, rude)).toBe(true);
    expect(canModerate(s, me)).toBe(false);
    expect(canModerate(s, bot)).toBe(false);
    expect(canModerate({ ...s, seat: null }, rude)).toBe(false);
  });

  it("the lobby: a ⋯ on each other person's line, named for them, and a muted one's name hidden", () => {
    const html = render(Lobby, run(seated(), mute("p2")));
    expect(html.match(/class="button player-more"/g)).toHaveLength(2); // p2 and p3: not me, not the bot
    expect(html).toContain(`aria-label="${T.playerActionsLabel("רותי")}"`);
    expect(html).toContain(`aria-label="${T.playerActionsLabel(T.mutedName)}"`);
    expect(html).not.toContain("גסגס");
    expect(html).toContain(T.mutedName);
  });

  it("the results: the muted player's name and answer hidden, everyone else's shown, the ⋯ in the standings", () => {
    const results = { round: 1, letter: "א", category: { id: "country", name: "ארץ" }, answers: [line(me, "אנגליה"), line(rude, "קללה"), line(other, "ארגנטינה")] };
    const html = render(Results, run(seated({ phase: "results", round: 1, lastResults: results }), mute("p2")));
    expect(html).not.toContain("גסגס");
    expect(html).not.toContain("קללה");
    expect(html).toContain(T.hiddenAnswer);
    expect(html).toContain("ארגנטינה");
    expect(html).toContain("רותי");
    expect(html.match(/class="button player-more"/g)).toHaveLength(2);
  });

  it("the vote: the muted player's answer and name hidden", () => {
    const voting = [{ playerId: "p2", nickname: "גסגס", answer: "קללה" }, { playerId: "p3", nickname: "רותי", answer: "אבוקדו" }];
    const html = render(Vote, run(seated({ phase: "voting", round: 1, voting }), mute("p2")));
    expect(html).not.toContain("גסגס");
    expect(html).not.toContain("קללה");
    expect(html).toContain(T.hiddenAnswer);
    expect(html).toContain("אבוקדו");
  });

  it("the end: a muted winner and a muted player waiting for the rematch shown by the muted name", () => {
    const html = render(End, run(seated({ phase: "ended", round: 2, winners: ["p2"], rematch: { players: ["p2"] } }), mute("p2")));
    expect(html).not.toContain("גסגס");
    expect(html).toContain(T.mutedName);
    expect(waitingForRematch(room({ rematch: { players: ["p2", "p3"] } }))).toEqual(["גסגס", "רותי"]);
  });

  it("a muted player's nickname shows again once unmuted", () => {
    const html = render(Lobby, run(seated(), mute("p2"), mute("p2", false)));
    expect(html).toContain("גסגס");
    expect(html).not.toContain(T.mutedName);
  });

  it("explains the report limit in its own words", () => {
    expect(errorText("too_many_reports")).toBe(ERRORS.too_many_reports);
    expect(ERRORS.too_many_reports).not.toBe(ERRORS.rate_limited);
  });
});

describe("the connection", () => {
  async function connected() {
    vi.useFakeTimers();
    const { GameConnection } = await import("../src/connection");
    const actions: Action[] = [];
    const conn = new GameConnection({ path: "/socket.io", dispatch: (a) => actions.push(a), onSeat: () => {} });
    fake.replies["room:resume"] = () => ({ ok: true, token: "n".repeat(32), state: room(), myAnswer: null });
    const started = conn.start(seat);
    await vi.advanceTimersByTimeAsync(0); // the fake socket connects on the next tick
    await started;
    actions.length = 0;
    return { conn, actions };
  }

  it("sends a report and remembers it once the game says yes", async () => {
    const { conn, actions } = await connected();
    fake.replies["player:report"] = () => ({ ok: true });
    await expect(conn.report("p2")).resolves.toBe(true);
    expect(fake.sent.filter((s) => s.event === "player:report")).toEqual([{ event: "player:report", payload: { playerId: "p2" } }]);
    expect(actions).toEqual([{ type: "reported", playerId: "p2" }]);
  });

  it("shows the game's refusal and remembers nothing", async () => {
    const { conn, actions } = await connected();
    fake.replies["player:report"] = () => ({ ok: false, error: "too_many_reports" });
    await expect(conn.report("p2")).resolves.toBe(false);
    expect(actions).toEqual([{ type: "error", code: "too_many_reports" }]);
  });

  it("mutes without telling the game", async () => {
    const { conn, actions } = await connected();
    const sent = fake.sent.length;
    conn.mute("p2", true);
    conn.mute("p2", false);
    expect(fake.sent).toHaveLength(sent);
    expect(actions).toEqual([mute("p2"), mute("p2", false)]);
  });
});

describe("kept for a reload", () => {
  const stored = new Map<string, string>();
  beforeAll(() => {
    (globalThis as { localStorage?: unknown }).localStorage = {
      getItem: (k: string) => stored.get(k) ?? null,
      setItem: (k: string, v: string) => void stored.set(k, v),
      removeItem: (k: string) => void stored.delete(k),
    };
  });
  afterAll(() => {
    delete (globalThis as { localStorage?: unknown }).localStorage;
  });
  afterEach(() => stored.clear());

  it("saves the room's lists, reads them back, and resumes into them", () => {
    const s = run(seated(), mute("p2"), { type: "reported", playerId: "p3" });
    saveModeration(s.moderation);
    expect(loadModeration()).toEqual({ room: "K7Q2MX", muted: ["p2"], reported: ["p3"] });
    // After a reload: the lists come back with the page, and apply once the seat is back in that room.
    const reloaded = { ...initialState, connection: "online" as const, moderation: loadModeration() };
    expect(isMuted(reloaded, "p2")).toBe(false); // no seat yet
    const resumed = reducer(reloaded, { type: "seated", seat, room: room(), receivedAt: Date.now() });
    expect(isMuted(resumed, "p2")).toBe(true);
    expect(isReported(resumed, "p3")).toBe(true);
  });

  it("removes the key when nothing is left to keep", () => {
    saveModeration({ room: "K7Q2MX", muted: ["p2"], reported: [] });
    expect(stored.size).toBe(1);
    saveModeration(noModeration);
    expect(stored.size).toBe(0);
    saveModeration({ room: "K7Q2MX", muted: [], reported: [] });
    expect(stored.size).toBe(0);
  });

  it.each([
    ["nothing", null],
    ["not JSON", "{"],
    ["no room", JSON.stringify({ muted: ["p2"], reported: [] })],
    ["ids that are not strings", JSON.stringify({ room: "K7Q2MX", muted: [1], reported: [] })],
    ["an id longer than the game makes", JSON.stringify({ room: "K7Q2MX", muted: ["x".repeat(65)], reported: [] })],
  ])("reads %s as no lists", (_name, value) => {
    if (value !== null) stored.set("rarebit.moderation", value);
    expect(loadModeration()).toEqual(noModeration);
  });

  it("keeps the newest 16 ids of a longer list", () => {
    const ids = Array.from({ length: 20 }, (_, i) => `p${i}`);
    stored.set("rarebit.moderation", JSON.stringify({ room: "K7Q2MX", muted: ids, reported: ["p1"] }));
    expect(loadModeration()).toEqual({ room: "K7Q2MX", muted: ids.slice(4), reported: ["p1"] });
  });
});
