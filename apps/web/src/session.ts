// The seat, kept in localStorage so a reload or a dropped connection gets the player back into
// their room, whom the player muted or reported there, and the keyboard they chose for answers. Storage
// can be missing or throw (private windows, blocked storage): the game still works, only a reload loses
// the seat.
import type { KeyboardChoice } from "./keys";
import { noModeration, type Moderation } from "./moderation";
import type { Seat } from "./store";

const SEAT = "rarebit.seat";
const NICKNAME = "rarebit.nickname";
const MODERATION = "rarebit.moderation";
const KEYBOARD = "rarebit.keyboard";
/**
 * The most ids kept per list. A room seats 8 at once, but players who leave free their seats, so a long
 * lobby can show more people: a longer list keeps its newest ids instead of being dropped.
 */
const MAX_IDS = 16;

function read(key: string): string | null {
  try {
    return localStorage.getItem(key);
  } catch {
    return null;
  }
}

function write(key: string, value: string | null): void {
  try {
    if (value === null) localStorage.removeItem(key);
    else localStorage.setItem(key, value);
  } catch {
    // no storage: nothing to keep
  }
}

export function loadSeat(): Seat | null {
  try {
    const s = JSON.parse(read(SEAT) ?? "null") as Partial<Seat> | null;
    return s && s.roomCode && s.playerId && s.token && s.nickname ? (s as Seat) : null;
  } catch {
    return null;
  }
}

export function saveSeat(seat: Seat | null): void {
  write(SEAT, seat ? JSON.stringify(seat) : null);
}

export function loadNickname(): string {
  return read(NICKNAME) ?? "";
}

export function saveNickname(nickname: string): void {
  write(NICKNAME, nickname);
}

/**
 * Whom this browser muted and reported in its room (ADR 0134), so a reload in the middle of a room keeps
 * them. It holds player ids only, for one room; a new room or leaving clears it (src/moderation.ts).
 */
export function loadModeration(): Moderation {
  try {
    const m = JSON.parse(read(MODERATION) ?? "null") as Partial<Moderation> | null;
    const ids = (v: unknown): v is string[] => Array.isArray(v) && v.every((id) => typeof id === "string" && id.length <= 64);
    return m && typeof m.room === "string" && ids(m.muted) && ids(m.reported)
      ? { room: m.room, muted: m.muted.slice(-MAX_IDS), reported: m.reported.slice(-MAX_IDS) }
      : noModeration;
  } catch {
    return noModeration;
  }
}

/**
 * The keyboard the player chose for a round's answer on a touchscreen (ADR 0144): null until they choose,
 * which means the game's own. Kept across rooms and reloads; anything else stored there reads as no choice.
 */
export function loadKeyboardChoice(): KeyboardChoice | null {
  const v = read(KEYBOARD);
  return v === "game" || v === "phone" ? v : null;
}

export function saveKeyboardChoice(choice: KeyboardChoice): void {
  write(KEYBOARD, choice);
}

export function saveModeration(m: Moderation): void {
  write(MODERATION, m.room !== null && (m.muted.length > 0 || m.reported.length > 0) ? JSON.stringify(m) : null);
}
