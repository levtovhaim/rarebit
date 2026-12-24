// Screen changes, for a screen reader: which screen shows, when focus moves to its heading, and the
// heading each screen gives it (src/screen.ts). The browser tests check the focus itself (tests/e2e).
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import type { GameConnection } from "../src/connection";
import { T } from "../src/copy";
import type { Phase, PublicPlayer, ResultLine, RoomSnapshot } from "../src/protocol";
import { focusHeading, screenKey, screenOf, shouldFocusHeading, type HeadingHost } from "../src/screen";
import { End, Home, Lobby, Lost, Results, Round, Vote } from "../src/screens";
import { initialState, type Seat, type State } from "../src/store";

const player = (id: string, nickname = id): PublicPlayer => ({ id, nickname, score: 10, strikes: 0, eliminated: false, left: false, connected: true });

function room(over: Partial<RoomSnapshot> = {}): RoomSnapshot {
  return {
    code: "K7Q2MX",
    type: "private",
    phase: "round",
    hostId: "p1",
    players: [player("p1", "דני"), player("p2", "רותי")],
    round: 1,
    maxRounds: 2,
    letter: "ב",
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

const seat: Seat = { roomCode: "K7Q2MX", playerId: "p1", token: "t".repeat(32), nickname: "דני" };
const inRoom = (over: Partial<RoomSnapshot> = {}): State => ({ ...initialState, connection: "online", seat, room: room(over) });

describe("which screen shows", () => {
  it.each<[string, State, string, string]>([
    ["no seat", { ...initialState, room: room() }, "home", "home"],
    ["a seat but no room yet", { ...initialState, seat }, "home", "home"],
    ["lost", { ...inRoom(), lost: true }, "lost", "lost"],
    ["the lobby", inRoom({ phase: "lobby", round: 0 }), "lobby", "lobby"],
    ["the quick-play countdown", inRoom({ phase: "countdown", round: 0 }), "lobby", "lobby"],
    ["a round", inRoom({ phase: "round", round: 2 }), "round", "round:2"],
    ["the vote", inRoom({ phase: "voting", round: 2 }), "vote", "vote:2"],
    ["the results", inRoom({ phase: "results", round: 2 }), "results", "results:2"],
    ["the end", inRoom({ phase: "ended", round: 2 }), "end", "end"],
  ])("%s", (_, state, name, key) => {
    expect(screenOf(state)).toBe(name);
    expect(screenKey(state)).toBe(key);
  });

  it("names another round's screen as a new screen", () => {
    expect(screenKey(inRoom({ phase: "results", round: 1 }))).not.toBe(screenKey(inRoom({ phase: "results", round: 2 })));
    expect(screenKey(inRoom({ phase: "lobby", round: 0 }))).toBe(screenKey(inRoom({ phase: "countdown", round: 0 })));
  });
});

describe("when focus moves to the new screen's heading", () => {
  it.each<[string | null, string, boolean, boolean]>([
    [null, "home", false, false], // the first screen: as any page load, nothing moves
    ["home", "home", false, false], // the same screen, re-rendered
    ["lobby", "lobby", false, false], // a player joined, or the quick-play countdown started
    ["home", "lobby", false, true],
    ["round:1", "vote:1", false, true],
    ["vote:1", "results:1", false, true],
    ["results:1", "end", false, true],
    ["results:1", "results:2", false, true],
    ["end", "lobby", false, true], // the rematch's new room
    ["results:1", "round:2", true, false], // the round's answer field took focus itself: typing starts at once
    ["lobby", "round:1", true, false],
    ["results:1", "round:2", false, true], // an eliminated player's round has no field: its heading
  ])("%s -> %s, focus already in the screen: %s", (previous, next, inScreen, expected) => {
    expect(shouldFocusHeading(previous, next, inScreen)).toBe(expected);
  });
});

/** A stand-in for a screen's <main>: one <h1>, or none. */
function screenWith(heading: { tabindex?: string } | null) {
  const calls: string[] = [];
  const attrs = new Map<string, string>(heading?.tabindex === undefined ? [] : [["tabindex", heading.tabindex]]);
  const h1 = {
    hasAttribute: (name: string) => attrs.has(name),
    setAttribute: (name: string, value: string) => {
      attrs.set(name, value);
      calls.push(`set ${name}=${value}`);
    },
    focus: () => {
      calls.push("focus");
    },
  };
  const host: HeadingHost = { querySelector: () => (heading ? h1 : null) };
  return { host, calls, attrs };
}

describe("focusing the heading", () => {
  it("makes it focusable from script only, then focuses it", () => {
    const s = screenWith({});
    expect(focusHeading(s.host)).toBe(true);
    expect(s.calls).toEqual(["set tabindex=-1", "focus"]);
  });

  it("keeps a tabindex the screen set itself", () => {
    const s = screenWith({ tabindex: "0" });
    expect(focusHeading(s.host)).toBe(true);
    expect(s.calls).toEqual(["focus"]);
    expect(s.attrs.get("tabindex")).toBe("0");
  });

  it("does nothing without a heading or a screen", () => {
    expect(focusHeading(screenWith(null).host)).toBe(false);
    expect(focusHeading(null)).toBe(false);
  });
});

describe("each screen's heading", () => {
  const conn = {} as GameConnection;
  const saved = { location: (globalThis as { location?: unknown }).location };
  beforeAll(() => {
    // The lobby builds the join link from the page's address.
    (globalThis as { location?: unknown }).location = { origin: "https://rarebit.example", pathname: "/", search: "" };
  });
  afterAll(() => {
    (globalThis as { location?: unknown }).location = saved.location;
  });

  const line = (over: Partial<ResultLine>): ResultLine => ({
    playerId: "p1",
    nickname: "דני",
    answer: "בלגיה",
    verdict: "valid",
    final: "valid",
    points: 10,
    strike: false,
    ...over,
  });
  const results = (answers: ResultLine[]) => ({ round: 1, letter: "ב", category: { id: "country", name: "ארץ" }, answers });

  function render(name: string, phase: Phase | null, over: Partial<RoomSnapshot> = {}): string {
    const state = phase === null ? { ...initialState, connection: "online" as const } : inRoom({ phase, ...over });
    const props = { state, conn, askLeave: () => {} };
    const el =
      name === "home"
        ? createElement(Home, { ...props, prefillCode: null })
        : name === "lost"
          ? createElement(Lost, props)
          : createElement({ lobby: Lobby, round: Round, vote: Vote, results: Results, end: End }[name]!, props);
    return renderToStaticMarkup(el);
  }

  it.each<[string, Phase | null, Partial<RoomSnapshot>]>([
    ["home", null, {}],
    ["lost", null, {}],
    ["lobby", "lobby", { round: 0, deadline: null }],
    ["round", "round", {}],
    ["vote", "voting", { voting: [{ playerId: "p2", nickname: "רותי", answer: "בבבב" }] }],
    ["results", "results", { lastResults: results([line({})]) }],
    ["end", "ended", { deadline: null, winners: ["p1"] }],
  ])("%s has one <main> with one <h1> in it", (name, phase, over) => {
    const html = render(name, phase, over);
    expect(html.match(/<main[\s>]/g)).toHaveLength(1);
    expect(html.match(/<h1[\s>]/g)).toHaveLength(1);
    expect(html.indexOf("<h1")).toBeGreaterThan(html.indexOf("<main"));
    expect(html.indexOf("<h1")).toBeLessThan(html.indexOf("</main>"));
  });

  it("the results' heading reads the player's own line with it", () => {
    const html = render("results", "results", { lastResults: results([line({ playerId: "p2", nickname: "רותי", answer: "ברזיל" }), line({})]) });
    expect(html).toMatch(/<h1 class="display title" aria-describedby="my-result">/);
    expect(html).toContain(`<p id="my-result" class="sr-only">${T.myResult(line({}))}</p>`);
  });

  // The vote's rule on its screen, and its count beside the verdict (ADR 0193).
  it("the vote says what a tie does", () => {
    const html = render("vote", "voting", { voting: [{ playerId: "p2", nickname: "רותי", answer: "בבבב" }] });
    expect(html).toContain(`<p class="lead">${T.voteRule}</p>`);
  });

  it.each<[string, Partial<ResultLine>, string]>([
    ["accepted", { final: "valid", votes: { yes: 2, no: 1 } }, "✓ התקבל בהצבעה · 2 בעד, 1 נגד"],
    ["a tie", { final: "invalid", points: 0, strike: true, votes: { yes: 1, no: 1 } }, "✗ נדחה בהצבעה · 1 בעד, 1 נגד · פסילה"],
    ["nobody voted", { final: "invalid", points: 0, strike: true, votes: { yes: 0, no: 0 } }, "✗ נדחה בהצבעה · אף אחד לא הצביע · פסילה"],
    ["a game that sends no count", { final: "invalid", points: 0, strike: true }, "✗ נדחה בהצבעה · פסילה"],
  ])("the results show the vote's count: %s", (_, over, text) => {
    const html = render("results", "results", { lastResults: results([line({ answer: "בבבב", verdict: "unknown", ...over })]) });
    expect(/<span class="verdict[^"]*">([^<]*)<\/span>/.exec(html)?.[1]).toBe(text);
  });

  it("the standings name a player's strikes in words, not as ✗ marks", () => {
    const players = [player("p1", "דני"), { ...player("p2", "רותי"), strikes: 2 }];
    const html = render("end", "ended", { deadline: null, winners: ["p1"], players });
    expect(html).toContain('<span class="strikes" role="img" aria-label="2 פסילה">✗✗</span>');
  });

  // A word of a category this one refuses (ADR 0194): its line alone says why, and so does the text read
  // with the heading when it's the player's own.
  it.each<[string, Partial<ResultLine>, boolean, boolean]>([
    ["the player's own refused word", { reason: "refused" }, true, true],
    ["someone else's", { playerId: "p2", nickname: "רותי", reason: "refused" }, true, false],
    ["an invalid answer with no reason, or from a game before it", {}, false, false],
    ["a reason this page doesn't know", { reason: "too_long" }, false, false],
  ])("the results say why a refused word doesn't count: %s", (_, over, shown, spoken) => {
    const invalid = line({ answer: "תפוח", verdict: "invalid", final: "invalid", points: 0, strike: true, ...over });
    const others = invalid.playerId === "p1" ? [line({ playerId: "p2", nickname: "רותי", answer: "עוגה" })] : [line({ answer: "עוגה" })];
    const html = render("results", "results", { lastResults: results([invalid, ...others]) });
    const text = "ירק או פרי לבד לא נחשב";
    expect(T.refusedWord).toBe(text);
    expect(html.split(`<span class="reason">${text}</span>`)).toHaveLength(shown ? 2 : 1);
    expect(html.includes(` ${text}.</p>`)).toBe(spoken);
    expect(html.split(text)).toHaveLength(1 + Number(shown) + Number(spoken));
  });

  // Leaving a game in progress (ADR 0131): a quiet control at the end of the top line, far from the
  // answer field and the clock, on every screen of a game; the lobby keeps its own button at the bottom.
  it.each<[string, Phase | null, Partial<RoomSnapshot>, boolean]>([
    ["home", null, {}, false],
    ["lobby", "lobby", { round: 0, deadline: null }, false],
    ["round", "round", {}, true],
    ["vote", "voting", { voting: [{ playerId: "p2", nickname: "רותי", answer: "בבבב" }] }, true],
    ["results", "results", { lastResults: results([line({})]) }, true],
    ["end", "ended", { deadline: null, winners: ["p1"] }, true],
  ])("%s: the way out of the game in the top line: %s", (name, phase, over, shown) => {
    const html = render(name, phase, over);
    const control = `<button type="button" class="button button-quiet head-leave" aria-label="${T.leaveGameLabel}">${T.leaveGame}</button>`;
    expect(html.includes(control)).toBe(shown);
    if (shown) expect(html.indexOf(control)).toBeLessThan(html.indexOf("</header>"));
  });

  it("the standings rank a player who left after everyone who stayed, tagged, with their points", () => {
    const players = [{ ...player("p2", "רותי"), score: 40, left: true, connected: false }, player("p1", "דני"), { ...player("p3", "נועה"), score: 5 }];
    const html = render("end", "ended", { deadline: null, winners: ["p1"], players });
    const table = html.slice(html.indexOf('<ul class="players">'));
    expect(table.indexOf("דני")).toBeLessThan(table.indexOf("נועה"));
    expect(table.indexOf("נועה")).toBeLessThan(table.indexOf("רותי"));
    expect(table).toContain(`<li class="gone"><span class="name"><bdi>רותי</bdi></span><span class="tag">${T.left}</span><span class="score">40</span>`);
  });

  it("the results of a player with no line (out of the game) describe nothing", () => {
    const html = render("results", "results", { lastResults: results([line({ playerId: "p2", nickname: "רותי" })]) });
    expect(html).not.toContain("aria-describedby");
    expect(html).not.toContain('id="my-result"');
  });
});

describe("the player's own result, in words", () => {
  it.each<[string, Pick<ResultLine, "answer" | "verdict" | "final" | "points" | "strike" | "votes">, string]>([
    ["valid", { answer: "בלגיה", verdict: "valid", final: "valid", points: 10, strike: false }, "התשובה שלכם: בלגיה. נכון. 10 נקודות."],
    ["one point", { answer: "בלגיה", verdict: "valid", final: "valid", points: 1, strike: false }, "התשובה שלכם: בלגיה. נכון. נקודה אחת."],
    ["wrong, with a strike", { answer: "ברזיל", verdict: "invalid", final: "invalid", points: 0, strike: true }, "התשובה שלכם: ברזיל. לא נכון. פסילה."],
    ["accepted by the vote", { answer: "בבבב", verdict: "unknown", final: "valid", points: 5, strike: false }, "התשובה שלכם: בבבב. התקבל בהצבעה. 5 נקודות."],
    [
      "with the vote's count",
      { answer: "בבבב", verdict: "unknown", final: "invalid", points: 0, strike: true, votes: { yes: 1, no: 2 } },
      "התשובה שלכם: בבבב. נדחה בהצבעה, 1 בעד, 2 נגד. פסילה.",
    ],
    ["no answer", { answer: "", verdict: "empty", final: "invalid", points: 0, strike: true }, "התשובה שלכם: בלי תשובה. פסילה."],
  ])("%s", (_, l, text) => {
    expect(T.myResult(l)).toBe(text);
  });
});
