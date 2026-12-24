// The parts of the game's client protocol the UI uses (apps/game/README.md → Protocol, ADR 0020).
// The room snapshot carries everything a screen needs; the UI renders from it alone.
export type Phase = "lobby" | "countdown" | "round" | "voting" | "results" | "ended";

export interface Reply {
  ok: boolean;
  error?: string;
  [key: string]: unknown;
}

/** The answer this player locked in for the running round, in room:resume's and room:sync's replies (ADR 0122). */
export interface LockedAnswer {
  round: number;
  answer: string;
}

/** A LockedAnswer from a reply, or null when there's none or it isn't one. */
export function lockedAnswer(value: unknown): LockedAnswer | null {
  if (!value || typeof value !== "object") return null;
  const v = value as Record<string, unknown>;
  return typeof v.round === "number" && typeof v.answer === "string" && v.answer !== "" ? { round: v.round, answer: v.answer } : null;
}

export interface PublicPlayer {
  id: string;
  nickname: string;
  score: number;
  strikes: number;
  eliminated: boolean;
  left: boolean;
  connected: boolean;
  /** A bot the server plays (ADR 0127). A game from before bots sends nothing: a person. */
  bot?: boolean;
}

export type Verdict = "valid" | "invalid" | "unknown" | "empty" | "blocked";

export interface ResultLine {
  playerId: string;
  nickname: string;
  answer: string;
  verdict: Verdict;
  /** Why it's "invalid", when the game says: "refused", a word of a category this one refuses (ADR 0194). */
  reason?: string;
  final: "valid" | "invalid";
  points: number;
  strike: boolean;
  /** How many voted for the answer and against it, when the room had a vote on it (ADR 0193). Absent from a game before it. */
  votes?: { yes: number; no: number };
}

export interface RoundResults {
  round: number;
  letter: string;
  category: { id: string; name: string };
  answers: ResultLine[];
}

export interface RoomSnapshot {
  code: string;
  type: "private" | "public";
  phase: Phase;
  hostId: string | null;
  players: PublicPlayer[];
  round: number;
  maxRounds: number;
  letter: string | null;
  category: { id: string; name: string } | null;
  deadline: number | null;
  serverNow: number;
  voting: Array<{ playerId: string; nickname: string; answer: string }> | null;
  lastResults: RoundResults | null;
  winners: string[] | null;
  notice: string | null;
  /** After the game: who moved to a new game with the same players, in the order they asked (ADR 0123). Absent from a game before it. */
  rematch?: { players: string[] } | null;
}

/** A room code: 6 characters, no 0/O/1/I/L. */
export const ROOM_CODE = /^[ABCDEFGHJKMNPQRSTUVWXYZ23456789]{6}$/;
export const MAX_PLAYERS = 8;
export const MIN_PRIVATE_PLAYERS = 2;
