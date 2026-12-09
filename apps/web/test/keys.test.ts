// The answer's keyboard (ADR 0144): what a key does to the field's text, which keyboard a round shows and
// remembers, the layout, the round's markup on each keyboard, and the visible area a round sizes itself to.
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import type { GameConnection } from "../src/connection";
import { T } from "../src/copy";
import { Keyboard, type KeysProps } from "../src/Keyboard";
import { COLUMNS, BOTTOM, HOLD_MS, REPEAT_MS, backspaceSpan, deleteBack, letterRows, repeatWhileHeld, typeAt, usesGameKeyboard } from "../src/keys";
import { locale } from "../src/locale";
import type { PublicPlayer, RoomSnapshot } from "../src/protocol";
import { Answer, Round } from "../src/screens";
import { loadKeyboardChoice, saveKeyboardChoice } from "../src/session";
import { initialState, type State } from "../src/store";
import { viewportVars, watchViewport, type VisualViewportLike } from "../src/viewport";

const K = locale.keyboard;

describe("which keyboard a round shows", () => {
  it.each<[boolean, "game" | "phone" | null, boolean]>([
    [true, null, true],
    [true, "game", true],
    [true, "phone", false],
    [false, null, false],
    [false, "game", false],
    [false, "phone", false],
  ])("touchscreen %s, chosen %s → the game's keys: %s", (touch, choice, keys) => {
    expect(usesGameKeyboard(touch, choice)).toBe(keys);
  });
});

describe("a key typed", () => {
  it.each<[string, string, number, number, string, number]>([
    ["appends at the caret at the end", "אב", 2, 2, "ג", 3],
    ["inserts at a caret inside", "אג", 1, 1, "ב", 2],
    ["replaces a selection", "אבגד", 1, 3, "ק", 2],
    ["replaces a selection made backwards", "אבגד", 3, 1, "ק", 2],
    ["types into an empty field", "", 0, 0, "ש", 1],
    ["types a space", "תל", 2, 2, " ", 3],
  ])("%s", (_, text, start, end, s, caret) => {
    const r = typeAt(text, start, end, s, 64);
    expect(r.caret).toBe(caret);
    expect(r.text).toBe(text.slice(0, Math.min(start, end)) + s + text.slice(Math.max(start, end)));
  });

  it("keeps a caret outside the text inside it", () => {
    expect(typeAt("אב", 9, 9, "ג", 64)).toEqual({ text: "אבג", caret: 3 });
    expect(typeAt("אב", -3, -1, "ג", 64)).toEqual({ text: "גאב", caret: 1 });
    expect(typeAt("אב", Number.NaN, Number.NaN, "ג", 64)).toEqual({ text: "אבג", caret: 3 });
  });

  it("never goes past the field's length", () => {
    const full = "א".repeat(64);
    expect(typeAt(full, 64, 64, "ב", 64)).toEqual({ text: full, caret: 64 });
    expect(typeAt("א".repeat(63), 63, 63, "בג", 64)).toEqual({ text: `${"א".repeat(63)}ב`, caret: 64 });
    // Over a selection there's room again.
    expect(typeAt(full, 0, 1, "ב", 64)).toEqual({ text: `ב${"א".repeat(63)}`, caret: 1 });
  });
});

describe("backspace", () => {
  it.each<[string, string, number, number, string, number]>([
    ["deletes the character before the caret", "אבג", 3, 3, "אב", 2],
    ["inside the text too", "אבג", 2, 2, "אג", 1],
    ["deletes a selection, and only it", "אבגד", 1, 3, "אד", 1],
    ["does nothing at the start", "אבג", 0, 0, "אבג", 0],
    ["does nothing in an empty field", "", 0, 0, "", 0],
    ["deletes a whole emoji, both of its halves", "א😀", 3, 3, "א", 1],
    ["deletes a lone half of a pair as one character", "א\ude00", 2, 2, "א", 1],
  ])("%s", (_, text, start, end, after, caret) => {
    expect(deleteBack(text, start, end)).toEqual({ text: after, caret });
  });
});

describe("the layout", () => {
  const rows = letterRows();

  it("is a Hebrew phone keyboard's: the standard rows, left to right, every letter and final form once", () => {
    expect(rows.map((r) => r.letters.join(""))).toEqual(["קראטוןםפ", "שדגכעיחלךף", "זסבהנמצתץ"]);
    const all = rows.flatMap((r) => r.letters);
    expect(new Set(all).size).toBe(27);
    for (let c = 0x05d0; c <= 0x05ea; c++) expect(all, String.fromCharCode(c)).toContain(String.fromCharCode(c));
  });

  it("fills the grid's width on every row: the first with backspace, a short one centered", () => {
    expect(COLUMNS).toBe(20);
    expect(backspaceSpan()).toBe(4);
    expect(2 * rows[0]!.letters.length + backspaceSpan()).toBe(COLUMNS);
    expect(rows[0]!.start).toBeNull();
    expect(rows[1]!.start).toBeNull();
    expect(rows[2]!.start).toBe(2);
    expect(K.marks.length * BOTTOM.mark + BOTTOM.space + BOTTOM.send).toBe(COLUMNS);
  });

  it("centers a row by whole columns, and gives backspace a letter's width at least", () => {
    // The first row's backspace takes what its letters leave; the second, three letters, sits in the middle.
    expect(letterRows(["אב", "אבג"]).map((r) => r.start)).toEqual([null, 8]);
    expect(backspaceSpan(["אבגדהוזחטי"])).toBe(2);
  });
});

function keys(over: Partial<KeysProps> = {}): string {
  const props: KeysProps = { letter: "ב", disabled: false, sendDisabled: false, sending: false, onType: () => {}, onDelete: () => {}, onSend: () => {}, ...over };
  return renderToStaticMarkup(createElement(Keyboard, props));
}

describe("the keys", () => {
  it("are one named group, laid out left to right in an RTL page", () => {
    const html = keys();
    expect(html).toMatch(new RegExp(`^<div class="keys" role="group" aria-label="${K.label}"><div class="keys-grid" dir="ltr">`));
    expect(html.match(/<button /g)).toHaveLength(27 + 1 + K.marks.length + 2);
  });

  it("name each key: a letter by itself, the rest in words", () => {
    const html = keys();
    expect(html).toContain('<button type="button" class="key" data-char="ק" translate="no"><span class="cap">ק</span></button>');
    expect(html).toContain(`aria-label="${K.backspace}"`);
    for (const m of K.marks) expect(html).toContain(`data-char="${m.char === "'" ? "&#x27;" : m.char}" translate="no" aria-label="${m.name}"`);
    expect(html).toContain(`<span class="cap">${K.space}</span>`);
    // What a key types is left alone by a page translator; the space and send keys' words aren't.
    expect(html.match(/ translate="no"/g)).toHaveLength(27 + K.marks.length);
    expect(html).toContain(`<button type="button" class="key key-send"><span class="cap">${T.send}</span></button>`);
  });

  it("mark the round's letter", () => {
    expect(keys({ letter: "ב" })).toContain('<button type="button" class="key key-lead" data-char="ב" translate="no">');
    expect(keys({ letter: null })).not.toContain("key-lead");
  });

  it("are all off when the time is up, and send is off with nothing to send", () => {
    expect(keys({ disabled: true }).match(/ disabled=""/g)).toHaveLength(27 + 1 + K.marks.length + 2);
    const html = keys({ sendDisabled: true });
    expect(html.match(/ disabled=""/g)).toHaveLength(1);
    expect(html).toContain('<button type="button" class="key key-send" disabled="">');
    expect(keys({ sending: true })).toContain(`<span class="cap">${T.sending}</span>`);
  });
});

const player = (id: string): PublicPlayer => ({ id, nickname: id, score: 0, strikes: 0, eliminated: false, left: false, connected: true });

function inRound(): State {
  const room: RoomSnapshot = {
    code: "K7Q2MX",
    type: "private",
    phase: "round",
    hostId: "p1",
    players: [player("p1"), player("p2")],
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
  };
  return { ...initialState, connection: "online", seat: { roomCode: room.code, playerId: "p1", token: "t".repeat(32), nickname: "p1" }, room };
}

function answer(touch: boolean, keysUp: boolean): string {
  const props = { state: inRound(), conn: {} as GameConnection, timeUp: false, touch, keys: keysUp, onChoose: () => {} };
  return renderToStaticMarkup(createElement(Answer, props));
}

const field = (html: string) => /<input id="answer"[^>]*>/.exec(html)?.[0] ?? "";

describe("the answer field", () => {
  it("tells the phone's keyboard what the answer is: Hebrew, right to left, sent with Enter, never corrected", () => {
    for (const html of [answer(false, false), answer(true, false), answer(true, true)]) {
      const f = field(html);
      for (const attr of ['lang="he"', 'dir="rtl"', 'autoComplete="off"', 'autoCorrect="off"', 'autoCapitalize="off"', 'spellCheck="false"', 'enterKeyHint="send"', 'maxLength="64"']) {
        expect(f, attr).toContain(attr);
      }
    }
  });

  it("on the game's keys: opens no keyboard of the phone's, says where the keys are, and sends from them", () => {
    const html = answer(true, true);
    expect(field(html)).toContain('inputMode="none"');
    expect(field(html)).toContain('aria-describedby="answer-keys"');
    expect(html).toContain(`<p id="answer-keys" class="sr-only">${K.hint}</p>`);
    expect(html).not.toContain('type="submit"');
    expect(html).toContain('class="keys" role="group"');
    expect(html).toContain(`<button type="button" class="button button-quiet keyboard-switch">${K.usePhone}</button>`);
    // The switch comes right before the field, for a screen reader too.
    expect(html.indexOf("keyboard-switch")).toBeLessThan(html.indexOf('<input id="answer"'));
  });

  it("on the phone's keyboard: a text keyboard, the send button, and on a touchscreen the way back", () => {
    for (const touch of [true, false]) {
      const html = answer(touch, false);
      expect(field(html)).toContain('inputMode="text"');
      expect(field(html)).not.toContain("aria-describedby");
      expect(html).toContain(`<button class="button button-ink" type="submit" disabled="">${T.send}</button>`);
      expect(html).not.toContain('class="keys"');
      expect(html.includes(`keyboard-switch">${K.useGame}</button>`)).toBe(touch);
    }
  });

  it("is in a round sheet that fits the screen; without a touchscreen, no keys", () => {
    const html = renderToStaticMarkup(createElement(Round, { state: inRound(), conn: {} as GameConnection, askLeave: () => {} }));
    expect(html).toMatch(/^<main class="sheet sheet-round">/);
    expect(html).not.toContain("keyboard-switch");
    expect(html).not.toContain('class="keys"');
  });
});

describe("the choice, kept for the next round and a reload", () => {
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

  it("is none until the player chooses, then what they chose", () => {
    expect(loadKeyboardChoice()).toBeNull();
    saveKeyboardChoice("phone");
    expect(stored.get("rarebit.keyboard")).toBe("phone");
    expect(loadKeyboardChoice()).toBe("phone");
    saveKeyboardChoice("game");
    expect(loadKeyboardChoice()).toBe("game");
  });

  it("reads anything else as no choice", () => {
    for (const junk of ["Phone", "", "true", '"phone"']) {
      stored.set("rarebit.keyboard", junk);
      expect(loadKeyboardChoice(), junk).toBeNull();
    }
  });

  it("is none without storage", () => {
    const saved = (globalThis as { localStorage?: unknown }).localStorage;
    (globalThis as { localStorage?: unknown }).localStorage = {
      getItem: () => {
        throw new Error("blocked");
      },
      setItem: () => {
        throw new Error("blocked");
      },
    };
    try {
      expect(loadKeyboardChoice()).toBeNull();
      expect(() => saveKeyboardChoice("phone")).not.toThrow();
    } finally {
      (globalThis as { localStorage?: unknown }).localStorage = saved;
    }
  });
});

describe("the visible area a round fits", () => {
  it("is the visual viewport's height and offset, in whole pixels", () => {
    expect(viewportVars({ height: 431.6, offsetTop: 120.2, scale: 1 })).toEqual({ "--vvh": "432px", "--vv-top": "120px" });
    expect(viewportVars({ height: 812, offsetTop: -3, scale: 1 })).toEqual({ "--vvh": "812px", "--vv-top": "0px" });
  });

  it("is the page's own under a pinch zoom, or with nothing to read", () => {
    expect(viewportVars({ height: 300, offsetTop: 40, scale: 2 })).toBeNull();
    expect(viewportVars({ height: 0, offsetTop: 0, scale: 1 })).toBeNull();
    expect(viewportVars({ height: Number.NaN, offsetTop: 0, scale: 1 })).toBeNull();
    expect(viewportVars({ height: 500, offsetTop: 0, scale: Number.NaN })).toBeNull();
  });
});

describe("a held key (backspace)", () => {
  beforeAll(() => vi.useFakeTimers());
  afterAll(() => vi.useRealTimers());

  it("acts once for a tap, on its click", () => {
    let n = 0;
    const key = repeatWhileHeld(() => n++);
    key.press();
    vi.advanceTimersByTime(HOLD_MS - 1);
    key.release();
    key.click();
    expect(n).toBe(1);
    vi.advanceTimersByTime(10 * REPEAT_MS);
    expect(n).toBe(1);
  });

  it("held, acts after the hold and then every repeat until let go, and the click that ends it adds nothing", () => {
    let n = 0;
    const key = repeatWhileHeld(() => n++);
    key.press();
    vi.advanceTimersByTime(HOLD_MS);
    expect(n).toBe(1);
    vi.advanceTimersByTime(3 * REPEAT_MS);
    expect(n).toBe(4);
    key.release();
    key.click();
    vi.advanceTimersByTime(10 * REPEAT_MS);
    expect(n).toBe(4);
    // The next tap is a tap again.
    key.press();
    key.release();
    key.click();
    expect(n).toBe(5);
  });

  it("calls the latest action, and a second press starts over", () => {
    const calls: string[] = [];
    let act = () => calls.push("a");
    const key = repeatWhileHeld(() => act());
    key.press();
    vi.advanceTimersByTime(HOLD_MS - 100);
    key.press();
    vi.advanceTimersByTime(HOLD_MS - 1);
    expect(calls).toEqual([]);
    act = () => calls.push("b");
    vi.advanceTimersByTime(1);
    expect(calls).toEqual(["b"]);
    key.release();
  });
});

describe("watching the visual viewport", () => {
  function fakes(v: { height: number; offsetTop: number; scale: number }) {
    const listeners = new Map<string, Set<() => void>>();
    const vv: VisualViewportLike = {
      ...v,
      addEventListener: (t, l) => void (listeners.get(t) ?? listeners.set(t, new Set()).get(t)!).add(l),
      removeEventListener: (t, l) => void listeners.get(t)?.delete(l),
    };
    const props = new Map<string, string>();
    const style = { setProperty: (k: string, val: string) => void props.set(k, val), removeProperty: (k: string) => void props.delete(k) };
    const fire = (t: string) => listeners.get(t)?.forEach((l) => l());
    return { vv, style, props, fire, count: () => [...listeners.values()].reduce((n, s) => n + s.size, 0) };
  }

  it("sets the variables at once and on every resize or scroll, and removes them when stopped", () => {
    const f = fakes({ height: 812, offsetTop: 0, scale: 1 });
    const stop = watchViewport(f.vv, f.style);
    expect(Object.fromEntries(f.props)).toEqual({ "--vvh": "812px", "--vv-top": "0px" });
    Object.assign(f.vv, { height: 420, offsetTop: 300 });
    f.fire("resize");
    expect(Object.fromEntries(f.props)).toEqual({ "--vvh": "420px", "--vv-top": "300px" });
    Object.assign(f.vv, { offsetTop: 280 });
    f.fire("scroll");
    expect(f.props.get("--vv-top")).toBe("280px");
    // A pinch zoom: the page's own size again.
    Object.assign(f.vv, { scale: 2 });
    f.fire("resize");
    expect(f.props.size).toBe(0);
    Object.assign(f.vv, { scale: 1 });
    f.fire("resize");
    expect(f.props.size).toBe(2);
    stop();
    expect(f.props.size).toBe(0);
    expect(f.count()).toBe(0);
  });
});
