// The home page with the phone's own keyboard up: when the page counts the keyboard as up (src/viewport.ts),
// and what the home's two fields tell that keyboard (src/screens.tsx, Home).
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, describe, expect, it } from "vitest";
import type { GameConnection } from "../src/connection";
import { hasNonCodeCharacters, normalizeCode } from "../src/location";
import { ROOM_CODE } from "../src/protocol";
import { Home } from "../src/screens";
import { initialState } from "../src/store";
import { KEYBOARD_PX, keyboardState, watchKeyboard, type KeyboardState, type ResizingViewport } from "../src/viewport";

describe("when the keyboard counts as up", () => {
  const at = (height: number, width = 375, scale = 1) => ({ width, height, scale });

  it("starts down, at the height it first sees", () => {
    expect(keyboardState(null, at(812))).toEqual({ width: 375, tallest: 812, up: false });
  });

  it("is up once the visible part is more than KEYBOARD_PX shorter than its tallest", () => {
    const start = keyboardState(null, at(812));
    expect(keyboardState(start, at(476))).toEqual({ width: 375, tallest: 812, up: true });
    expect(keyboardState(start, at(812 - KEYBOARD_PX)).up).toBe(false);
    expect(keyboardState(start, at(812 - KEYBOARD_PX - 1)).up).toBe(true);
  });

  it("ignores a browser's own bars, and learns a taller height when they hide", () => {
    // Chrome's address bar shows and hides as the page scrolls: about 56 px.
    let s: KeyboardState = keyboardState(null, at(756));
    s = keyboardState(s, at(812));
    expect(s).toEqual({ width: 375, tallest: 812, up: false });
    s = keyboardState(s, at(756));
    expect(s.up).toBe(false);
    // The keyboard opens: measured against the tallest, 812.
    expect(keyboardState(s, at(640)).up).toBe(true);
  });

  it("is down again when the keyboard closes", () => {
    const up = keyboardState(keyboardState(null, at(667)), at(407));
    expect(up.up).toBe(true);
    expect(keyboardState(up, at(667)).up).toBe(false);
  });

  it("changes nothing while the page is pinch-zoomed or the size can't be read", () => {
    const up = keyboardState(keyboardState(null, at(812)), at(476));
    expect(keyboardState(up, at(300, 375, 2))).toBe(up);
    expect(keyboardState(up, at(0))).toBe(up);
    expect(keyboardState(up, at(Number.NaN))).toBe(up);
    expect(keyboardState(up, at(476, 375, Number.NaN))).toBe(up);
  });

  it("starts again at a new width: the phone turned", () => {
    const portrait = keyboardState(keyboardState(null, at(812)), at(476));
    expect(keyboardState(portrait, at(375, 812))).toEqual({ width: 812, tallest: 375, up: false });
    // A fraction of a pixel isn't a new width.
    expect(keyboardState(portrait, at(476, 375.4)).up).toBe(true);
  });
});

describe("watching for the keyboard", () => {
  function fake(height: number) {
    const listeners = new Set<() => void>();
    const vv: ResizingViewport = {
      width: 375,
      height,
      scale: 1,
      addEventListener: (_t, l) => void listeners.add(l),
      removeEventListener: (_t, l) => void listeners.delete(l),
    };
    const resize = (h: number) => {
      vv.height = h;
      listeners.forEach((l) => l());
    };
    return { vv, resize, count: () => listeners.size };
  }

  it("tells only when the keyboard goes up or down, and stops", () => {
    const f = fake(812);
    const seen: boolean[] = [];
    const stop = watchKeyboard(f.vv, (up) => seen.push(up));
    expect(seen).toEqual([]);
    f.resize(760); // a browser bar: not the keyboard
    f.resize(476); // the keyboard opens
    f.resize(470); // its suggestion bar: still up, nothing to tell
    f.resize(812); // it closes
    expect(seen).toEqual([true, false]);
    stop();
    expect(f.count()).toBe(0);
    f.resize(476);
    expect(seen).toEqual([true, false]);
  });
});

describe("the home's fields and the phone's keyboard", () => {
  const conn = {} as GameConnection;
  const home = (prefillCode: string | null) =>
    renderToStaticMarkup(createElement(Home, { state: { ...initialState, connection: "online" as const }, conn, askLeave: () => {}, prefillCode }));
  const input = (html: string, id: string) => html.match(new RegExp(`<input id="${id}"[^>]*>`))?.[0] ?? "";
  // React writes the names as it spells them (autoComplete=); HTML reads them in any case.
  const attrs = (tag: string) => tag.replace(/ ([\w-]+)=/g, (_, name: string) => ` ${name.toLowerCase()}=`);

  afterEach(() => {
    delete (globalThis as { localStorage?: unknown }).localStorage;
  });

  it("asks for a nickname with no corrections, and Enter finishes it", () => {
    const html = home(null);
    const nickname = attrs(input(html, "nickname"));
    for (const attr of ['autocomplete="nickname"', 'autocorrect="off"', 'autocapitalize="off"', 'spellcheck="false"', 'enterkeyhint="done"']) {
      expect(nickname).toContain(attr);
    }
    // Empty, it keeps the page's direction (its Hebrew example reads right to left), and no inputmode: the
    // phone's own keyboard, which has the Latin letters and digits a nickname may use.
    expect(nickname).not.toContain("dir=");
    expect(nickname).not.toContain("inputmode");
    // Away from a keyboard (the server's render), the home is the full one.
    expect(html).toContain('<main class="sheet sheet-home">');
  });

  it("joins on Enter when a join link brought a room code", () => {
    expect(attrs(input(home("XYZ789"), "nickname"))).toContain('enterkeyhint="go"');
    expect(attrs(input(home("XYZ78"), "nickname"))).toContain('enterkeyhint="done"');
  });

  it("lets a saved Latin nickname read left to right", () => {
    (globalThis as { localStorage?: unknown }).localStorage = { getItem: (k: string) => (k === "rarebit.nickname" ? "Noa" : null) };
    const nickname = input(home(null), "nickname");
    expect(nickname).toContain('value="Noa"');
    expect(nickname).toContain('dir="auto"');
  });

  it("takes the room code in capitals, with no corrections, and Enter joins", () => {
    const code = attrs(input(home(null), "code"));
    for (const attr of ['autocapitalize="characters"', 'autocomplete="off"', 'autocorrect="off"', 'spellcheck="false"', 'enterkeyhint="go"', 'dir="ltr"']) {
      expect(code).toContain(attr);
    }
    // A code has letters as well as digits (ROOM_CODE): no digits-only keyboard.
    expect(code).not.toContain("inputmode");
    // No note until a key a code can't have.
    expect(code).toContain('aria-invalid="false"');
    expect(code).not.toContain("aria-describedby");
  });
});

describe("the room code takes English letters and digits only", () => {
  it("drops a Hebrew layout's letters and anything else a code can't have", () => {
    expect(normalizeCode("שנב234")).toBe("234");
    expect(normalizeCode("ab!c.2@34")).toBe("ABC234");
    expect(normalizeCode("abc٢٣٤")).toBe("ABC");
    expect(ROOM_CODE.test(normalizeCode("k7q 2-mx"))).toBe(true);
  });

  it("tells a key a code can't have from spaces and dashes", () => {
    for (const typed of ["ש", "abcש", "abc.", "١"]) expect(hasNonCodeCharacters(typed), typed).toBe(true);
    for (const typed of ["", "abc234", "K7Q 2-MX"]) expect(hasNonCodeCharacters(typed), typed).toBe(false);
  });
});
