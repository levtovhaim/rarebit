// The part of the page a player can see, for a round (ADR 0145) and for the home page. When the phone's own
// keyboard opens, the visible area shrinks to what's above it. Android's Chrome and Firefox resize the page to
// it (interactive-widget=resizes-content in index.html), but iOS Safari doesn't: it keeps the page's height,
// lays the keyboard over it, and scrolls the page to show the field, which pushes the letter, the category
// and the clock off the top. So a round sizes itself to the visual viewport, from the VisualViewport API:
// its height and how far it's scrolled into the page, as two CSS variables the round's sheet reads
// (styles.css, .sheet-round). Set through the CSSOM, which the page's Content-Security-Policy allows.
import { useLayoutEffect, useState } from "react";
import { flushSync } from "react-dom";

/** The fields of window.visualViewport this reads. */
export interface Viewport {
  height: number;
  offsetTop: number;
  scale: number;
}

/** The CSS variables a round reads; unset (null) means the page's own height (100dvh), from the top. */
export interface ViewportVars {
  "--vvh": string;
  "--vv-top": string;
}

/**
 * The variables for a visual viewport. A pinch zoom shrinks the visual viewport too, but there the player
 * wants the page larger, not refitted into the zoomed area: past a scale of 1 the round keeps the page's own
 * size (and the browser pans as it does on any page).
 */
export function viewportVars(v: Viewport): ViewportVars | null {
  if (!(v.scale <= 1.01) || !(v.height > 0)) return null;
  return { "--vvh": `${Math.round(v.height)}px`, "--vv-top": `${Math.max(0, Math.round(v.offsetTop))}px` };
}

const NAMES = ["--vvh", "--vv-top"] as const;

/** What watchViewport needs of window.visualViewport and of an element's style. */
export interface VisualViewportLike extends Viewport {
  addEventListener(type: "resize" | "scroll", listener: () => void): void;
  removeEventListener(type: "resize" | "scroll", listener: () => void): void;
}
export interface StyleLike {
  setProperty(name: string, value: string): void;
  removeProperty(name: string): void;
}

/**
 * Keeps the visual viewport's variables on a style, now and on every resize or scroll of the viewport;
 * returns what stops it, which also removes them.
 */
export function watchViewport(vv: VisualViewportLike, style: StyleLike): () => void {
  const update = () => {
    const vars = viewportVars(vv);
    for (const name of NAMES) {
      if (vars) style.setProperty(name, vars[name]);
      else style.removeProperty(name);
    }
  };
  update();
  vv.addEventListener("resize", update);
  vv.addEventListener("scroll", update);
  return () => {
    vv.removeEventListener("resize", update);
    vv.removeEventListener("scroll", update);
    for (const name of NAMES) style.removeProperty(name);
  };
}

/** While mounted, keeps the visual viewport's variables on the document's root element. */
export function useViewportVars(): void {
  useLayoutEffect(() => {
    const vv = typeof window === "undefined" ? undefined : window.visualViewport;
    return vv ? watchViewport(vv, document.documentElement.style) : undefined;
  }, []);
}

// ---- The phone's own keyboard, on the home page ------------------------------------------------------------
// The home page's fields take a nickname and a room code, Latin letters and digits included, so they keep the
// phone's own keyboard (the game's keys type Hebrew answers only). While that keyboard is up, the home shows
// what the player needs next: its heading, the field and the buttons right under it (styles.css,
// .sheet-typing). The page tells the keyboard is up from the visible part's height, not from a field's focus:
// focus moves the moment a finger lands on a button, and a layout that changed then would move the button from
// under the finger before the tap ends. The visible part shrinks and grows only as the keyboard opens and
// closes, after the tap.

/**
 * How much shorter than its tallest the visible part gets before the keyboard counts as up: more than a
 * browser's own bars take as they show and hide (about 60 to 110 px), less than any phone's keyboard (200 px
 * and more in portrait).
 */
export const KEYBOARD_PX = 150;

/** The fields of window.visualViewport keyboardState reads. */
export interface ViewportSize {
  width: number;
  height: number;
  scale: number;
}

/** The visible part's tallest height at its width, and whether the keyboard is up. */
export interface KeyboardState {
  width: number;
  tallest: number;
  up: boolean;
}

/**
 * The state after the visible part's size changed. A pinch zoom shrinks it too, so a zoomed page changes
 * nothing; a new width (the phone turned) starts again from its height.
 */
export function keyboardState(prev: KeyboardState | null, v: ViewportSize): KeyboardState {
  const readable = v.scale <= 1.01 && v.height > 0;
  if (prev && !readable) return prev;
  if (!prev || Math.abs(v.width - prev.width) > 1) return { width: v.width, tallest: v.height, up: false };
  const tallest = Math.max(prev.tallest, v.height);
  return { width: v.width, tallest, up: v.height < tallest - KEYBOARD_PX };
}

/** What watchKeyboard needs of window.visualViewport. */
export interface ResizingViewport extends ViewportSize {
  addEventListener(type: "resize", listener: () => void): void;
  removeEventListener(type: "resize", listener: () => void): void;
}

/** Calls `changed` whenever the keyboard goes up or down; returns what stops it. */
export function watchKeyboard(vv: ResizingViewport, changed: (up: boolean) => void): () => void {
  let state = keyboardState(null, vv);
  const update = () => {
    const next = keyboardState(state, vv);
    const moved = next.up !== state.up;
    state = next;
    if (moved) changed(next.up);
  };
  vv.addEventListener("resize", update);
  return () => vv.removeEventListener("resize", update);
}

/**
 * Whether the phone's own keyboard is up, while mounted. The new layout is drawn at once (flushSync), in the
 * same frame as the resize, so the old one never shows over the keyboard.
 */
export function useKeyboardUp(): boolean {
  const [up, setUp] = useState(false);
  useLayoutEffect(() => {
    const vv = typeof window === "undefined" ? undefined : window.visualViewport;
    return vv ? watchKeyboard(vv, (now) => flushSync(() => setUp(now))) : undefined;
  }, []);
  return up;
}
