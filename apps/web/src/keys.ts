// The answer's keyboard (ADR 0144). On a touchscreen a round types its answer on the game's own Hebrew keys
// (src/Keyboard.tsx), unless the player chose the phone's keyboard: the phone's opens over half the screen,
// pushes the letter, the category and the clock out of view, may be set to another language, and corrects
// a Hebrew answer into another word. The answer field stays a real <input> either way: its value, its caret,
// a hardware keyboard and Enter work as before. This file holds what the keys do to the field's text, which
// keyboard a round shows, and the layout's grid.
import { useSyncExternalStore } from "react";
import { locale } from "./locale";

/** The player's choice, kept in localStorage (src/session.ts); no choice means the game's keyboard. */
export type KeyboardChoice = "game" | "phone";

/** Whether a round shows the game's keyboard: on a touchscreen, unless the player chose the phone's. */
export function usesGameKeyboard(touch: boolean, choice: KeyboardChoice | null): boolean {
  return touch && choice !== "phone";
}

/** The field's text after a key, and where its caret goes. */
export interface Edit {
  text: string;
  caret: number;
}

const clamp = (n: number, max: number) => Math.min(Math.max(Number.isFinite(n) ? Math.trunc(n) : max, 0), max);

/** The selection [start, end) as it is in `text`: in order, inside the text. */
function span(text: string, start: number, end: number): [number, number] {
  const a = clamp(start, text.length);
  const b = clamp(end, text.length);
  return a <= b ? [a, b] : [b, a];
}

/** Types `s` over the selection, as a keyboard does, never past `max` characters (the field's maxLength). */
export function typeAt(text: string, start: number, end: number, s: string, max: number): Edit {
  const [a, b] = span(text, start, end);
  const add = s.slice(0, Math.max(0, max - (text.length - (b - a))));
  if (add === "") return { text, caret: b };
  return { text: text.slice(0, a) + add + text.slice(b), caret: a + add.length };
}

/**
 * Deletes the selection, or else the character before the caret: a whole one, so an emoji typed on a
 * hardware keyboard (two UTF-16 units) never leaves half of itself behind.
 */
export function deleteBack(text: string, start: number, end: number): Edit {
  const [a, b] = span(text, start, end);
  if (a !== b) return { text: text.slice(0, a) + text.slice(b), caret: a };
  if (a === 0) return { text, caret: 0 };
  const low = text.charCodeAt(a - 1);
  const high = a >= 2 ? text.charCodeAt(a - 2) : 0;
  const n = low >= 0xdc00 && low <= 0xdfff && high >= 0xd800 && high <= 0xdbff ? 2 : 1;
  return { text: text.slice(0, a - n) + text.slice(a), caret: a - n };
}

/**
 * The keys' grid: COLUMNS columns, a letter two of them wide. The widest row, ten letters, fills it; a
 * shorter letter row is centered (by whole columns), as on a phone; the first row ends in backspace.
 */
export const COLUMNS = 20;
export const BOTTOM = { mark: 2, space: 10, send: 6 } as const;

export interface LetterRow {
  letters: string[];
  /** The first letter's grid column (1-based), when the row starts later than the first column. */
  start: number | null;
}

/** The locale's letter rows on the grid. */
export function letterRows(rows: readonly string[] = locale.keyboard.rows): LetterRow[] {
  return rows.map((row, i) => {
    const letters = [...row];
    const free = COLUMNS - 2 * letters.length - (i === 0 ? backspaceSpan(rows) : 0);
    return { letters, start: free >= 2 ? Math.floor(free / 2) + 1 : null };
  });
}

/** Backspace takes what the first row leaves, at least as wide as a letter. */
export function backspaceSpan(rows: readonly string[] = locale.keyboard.rows): number {
  return Math.max(2, COLUMNS - 2 * [...(rows[0] ?? "")].length);
}

/**
 * Whether the screen is a touchscreen: the primary pointer is coarse (a finger). A phone or a tablet is; a
 * laptop with a touchscreen and a mouse isn't, nor a tablet with a trackpad: there the field is typed on as
 * it always was. Read once per render, and again when it changes (a tablet's trackpad plugged in).
 */
const COARSE = "(pointer: coarse)";

function subscribe(onChange: () => void): () => void {
  if (typeof matchMedia !== "function") return () => {};
  const query = matchMedia(COARSE);
  query.addEventListener("change", onChange);
  return () => query.removeEventListener("change", onChange);
}

const touchNow = () => typeof matchMedia === "function" && matchMedia(COARSE).matches;

export function useTouchScreen(): boolean {
  // On the server (the unit tests' static rendering) there is no screen: no touch.
  return useSyncExternalStore(subscribe, touchNow, () => false);
}

/** A held backspace deletes again after this long, then every REPEAT_MS, as a phone's does. */
export const HOLD_MS = 450;
export const REPEAT_MS = 75;

/** A key that acts again and again while it's held (backspace). */
export interface Repeater {
  /** The finger is down: act once `hold` ms from now, then every `every` ms. */
  press(): void;
  /** The finger is up, or the key is off: stop. */
  release(): void;
  /** The key's click: acts once, unless a hold already acted (that click ends the hold). */
  click(): void;
}

/** What a held key does, on the page's timers; `act` is read when it runs, so it can change. */
export function repeatWhileHeld(act: () => void, hold = HOLD_MS, every = REPEAT_MS): Repeater {
  let wait: ReturnType<typeof setTimeout> | undefined;
  let again: ReturnType<typeof setInterval> | undefined;
  let held = false;
  const release = () => {
    clearTimeout(wait);
    clearInterval(again);
  };
  return {
    press() {
      release();
      held = false;
      wait = setTimeout(() => {
        held = true;
        act();
        again = setInterval(act, every);
      }, hold);
    },
    release,
    click() {
      if (held) held = false;
      else act();
    },
  };
}
