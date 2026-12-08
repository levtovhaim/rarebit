// Quick play against bots (ADR 0127): the lobby's button asks the game for bots, and every list that names
// a player tags a bot as one ("בוט"), never a person.
import { createElement, isValidElement, type ReactElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { canAskForBots, isBot } from "../src/bots";
import type { GameConnection } from "../src/connection";
import { T } from "../src/copy";
import type { PublicPlayer, ResultLine, RoomSnapshot } from "../src/protocol";
import { End, Lobby, Results, Vote } from "../src/screens";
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
afterEach(() => fake.reset());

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
const bot = player("b1", "שועל המילים", { bot: true });
const human = player("p2", "רותי", { bot: false });

function room(over: Partial<RoomSnapshot> = {}): RoomSnapshot {
  return {
    code: "K7Q2MX",
    type: "public",
    phase: "lobby",
    hostId: null,
    players: [me],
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
    ...over,
  };
}

const seat: Seat = { roomCode: "K7Q2MX", playerId: "p1", token: "t".repeat(32), nickname: "דני" };
const inRoom = (over: Partial<RoomSnapshot> = {}): State => ({ ...initialState, connection: "online", seat, room: room(over) });

/** The page's markup of one screen. */
function render(screen: (props: { state: State; conn: GameConnection; askLeave: () => void }) => ReactNode, state: State, conn = {} as GameConnection): string {
  return renderToStaticMarkup(createElement(screen, { state, conn, askLeave: () => {} }));
}

/** The markup of each list item (a player, a result line) that names this nickname. */
function itemOf(html: string, nickname: string): string {
  const items = html
    .split("<li>")
    .slice(1)
    .map((li) => li.split("</li>")[0]!)
    .filter((li) => li.includes(`>${nickname}</bdi>`));
  expect(items, `one list item names ${nickname}`).toHaveLength(1);
  return items[0]!;
}

const TAG = `<span class="tag">${T.bot}</span>`;

describe("who is a bot", () => {
  it("is read from the room's players, by id", () => {
    const r = room({ players: [me, bot, human] });
    expect(isBot(r, "b1")).toBe(true);
    expect(isBot(r, "p1")).toBe(false); // a game from before bots sends no flag: a person
    expect(isBot(r, "p2")).toBe(false);
    expect(isBot(r, "nobody")).toBe(false);
  });

  it.each<[string, Partial<RoomSnapshot>, boolean]>([
    ["quick play, waiting for players", {}, true],
    ["quick play, the countdown running", { phase: "countdown", deadline: Date.now() + 10_000, players: [me, human, player("p3", "נועה")] }, true],
    ["quick play, the bots already in", { phase: "countdown", players: [me, bot] }, false],
    ["quick play, no seat free", { players: Array.from({ length: 8 }, (_, i) => player(`p${i}`, `שחקן ${i}`)) }, false],
    ["a private room", { type: "private", hostId: "p1" }, false],
    ["the game started", { phase: "round", round: 1 }, false],
  ])("the lobby offers bots: %s", (_, over, offered) => {
    expect(canAskForBots(room(over))).toBe(offered);
    expect(render(Lobby, inRoom(over)).includes(T.playBots)).toBe(offered);
  });
});

describe("the lobby's button", () => {
  it("is a real button with its hint, above leaving, and the waiting note stays", () => {
    const html = render(Lobby, inRoom());
    expect(html).toContain(`<button class="button button-ink choice"><span>${T.playBots}</span><small>${T.playBotsHint}</small></button>`);
    expect(html.indexOf(T.playBots)).toBeLessThan(html.indexOf(T.leave));
    expect(html).toContain(T.quickplayNeeds);
  });

  it("sends quickplay:bots, and shows the game's refusal", async () => {
    const { GameConnection } = await import("../src/connection");
    const actions: Action[] = [];
    const conn = new GameConnection({ path: "/socket.io", dispatch: (a) => actions.push(a), onSeat: () => {} });
    fake.replies["room:resume"] = () => ({ ok: true, token: "n".repeat(32), state: room() });
    await conn.start(seat);
    const state = () => actions.reduce(reducer, initialState);

    fake.replies["quickplay:bots"] = () => ({ ok: true });
    press(lobbyButton(state(), conn, T.playBots));
    await vi.waitFor(() => expect(fake.sent.at(-1)).toEqual({ event: "quickplay:bots", payload: {} }));
    await vi.waitFor(() => expect(fake.sent.filter((s) => s.event === "quickplay:bots")).toHaveLength(1));
    expect(state().error).toBeNull();

    fake.replies["quickplay:bots"] = () => ({ ok: false, error: "already_started" });
    await conn.playBots();
    expect(state().error).toBe("already_started");
    conn.close();
  });
});

describe("the bot tag", () => {
  const players = [me, bot, human];

  it("in the lobby: beside the bot, not beside a person", () => {
    const html = render(Lobby, inRoom({ phase: "countdown", deadline: Date.now(), players }));
    expect(itemOf(html, bot.nickname)).toContain(TAG);
    expect(itemOf(html, me.nickname)).not.toContain(TAG);
    expect(itemOf(html, human.nickname)).not.toContain(TAG);
  });

  it("in a private room a rematch brought the bots into", () => {
    const html = render(Lobby, inRoom({ type: "private", hostId: "p1", players: [me, bot] }));
    expect(itemOf(html, bot.nickname)).toContain(TAG);
    expect(itemOf(html, me.nickname)).not.toContain(TAG);
  });

  const line = (p: PublicPlayer, answer: string): ResultLine => ({
    playerId: p.id,
    nickname: p.nickname,
    answer,
    verdict: "valid",
    final: "valid",
    points: 10,
    strike: false,
  });

  it("in a round's results: the line and the standings", () => {
    const lastResults = { round: 1, letter: "ב", category: { id: "animal", name: "חי" }, answers: [line(me, "ברווז"), line(bot, "בבון"), line(human, "בונה")] };
    const html = render(Results, inRoom({ phase: "results", round: 1, deadline: Date.now() + 5_000, players, lastResults }));
    const [lines, standings] = html.split(`<ul class="players">`) as [string, string];
    expect(itemOf(lines, bot.nickname)).toContain(TAG);
    expect(itemOf(lines, me.nickname)).not.toContain(TAG);
    expect(itemOf(lines, human.nickname)).not.toContain(TAG);
    expect(itemOf(standings, bot.nickname)).toContain(TAG);
    expect(itemOf(standings, human.nickname)).not.toContain(TAG);
  });

  it("on an answer being voted on", () => {
    const voting = [
      { playerId: "b1", nickname: bot.nickname, answer: "בבבב" },
      { playerId: "p2", nickname: human.nickname, answer: "בגגג" },
    ];
    const html = render(Vote, inRoom({ phase: "voting", round: 1, deadline: Date.now() + 5_000, players, voting }));
    expect(html).toContain(`<bdi>${bot.nickname}</bdi>${TAG}`);
    expect(html).toContain(`<bdi>${human.nickname}</bdi></span>`);
  });

  it("in the final ranking and on a bot that won", () => {
    const ranked = [{ ...bot, score: 20 }, { ...me, score: 10 }, human];
    const html = render(End, inRoom({ phase: "ended", round: 2, players: ranked, winners: ["b1"] }));
    expect(html).toContain(`<span class="winner"><bdi>${bot.nickname}</bdi>${TAG}</span>`);
    expect(itemOf(html, bot.nickname)).toContain(TAG);
    expect(itemOf(html, me.nickname)).not.toContain(TAG);
    expect(itemOf(html, human.nickname)).not.toContain(TAG);
  });
});

/**
 * The lobby's element tree, as rendered for this state, with its click handlers: the Lobby runs inside a
 * component that keeps what it returned (a server render runs no handler, so the test calls one itself).
 */
function lobbyButton(state: State, conn: GameConnection, text: string): ReactElement<{ onClick?: () => void; disabled?: boolean }> {
  let tree: ReactNode = null;
  function Capture() {
    tree = Lobby({ state, conn, askLeave: () => {} });
    return tree;
  }
  renderToStaticMarkup(createElement(Capture));
  const found = findButton(tree, text);
  if (!found) throw new Error(`no button with the text ${text}`);
  return found;
}

function textOf(node: ReactNode): string {
  if (typeof node === "string" || typeof node === "number") return String(node);
  if (Array.isArray(node)) return node.map(textOf).join("");
  if (isValidElement<{ children?: ReactNode }>(node)) return textOf(node.props.children);
  return "";
}

function findButton(node: ReactNode, text: string): ReactElement<{ onClick?: () => void; disabled?: boolean }> | null {
  if (Array.isArray(node)) {
    for (const child of node) {
      const found = findButton(child, text);
      if (found) return found;
    }
    return null;
  }
  if (!isValidElement<{ children?: ReactNode }>(node)) return null;
  if (node.type === "button" && textOf(node).includes(text)) return node as ReactElement<{ onClick?: () => void; disabled?: boolean }>;
  return findButton(node.props.children, text);
}

function press(button: ReactElement<{ onClick?: () => void; disabled?: boolean }>): void {
  expect(button.props.disabled).toBe(false);
  button.props.onClick?.();
}
