// The room as stored in Redis, and the part of it clients see.
import type { Evaluated, Player, Verdict, VoteCount } from "./rules.js";

export type RoomType = "private" | "public";

/**
 * lobby → countdown → round → (voting) → results → round → ... → ended.
 * A private room's host moves it from lobby to countdown; a public room moves when enough
 * players have joined. Every phase but lobby and ended has a deadline in Redis.
 */
export type Phase = "lobby" | "countdown" | "round" | "voting" | "results" | "ended";

export interface CategoryRef {
  id: string;
  name: string;
}

export interface PendingAnswer extends Evaluated {
  nickname: string;
  /** The validator couldn't check it (unavailable): "unknown" for want of an answer, not its own. */
  unchecked?: boolean;
}

export interface ResultLine {
  playerId: string;
  nickname: string;
  answer: string;
  verdict: Verdict;
  /** Why it's "invalid", for a word of a category this one refuses (ADR 0194). Absent for every other answer. */
  reason?: "refused";
  final: "valid" | "invalid";
  points: number;
  strike: boolean;
  /**
   * How many voted for the answer and against it, when the room had a vote on it (ADR 0193). Absent on every other
   * answer, and in a room a game pod from before it wrote.
   */
  votes?: VoteCount;
  /**
   * The key the round was scored with (the validator's, or the filter's fallback starting with "~"), for the
   * answers stream (ADR 0169). Absent in a room a game pod from before it wrote. Kept out of the players' snapshot.
   */
  key?: string;
}

export interface RoundResult {
  round: number;
  letter: string;
  category: CategoryRef;
  answers: ResultLine[];
}

/**
 * A new game with the same players, after this one ended (ADR 0123): the private room it's in, and
 * who has moved there (this room's player id -> their id in the new room).
 */
export interface Rematch {
  code: string;
  moved: Record<string, string>;
}

export interface Room {
  code: string;
  type: RoomType;
  phase: Phase;
  hostId: string | null;
  players: Player[];
  maxRounds: number;
  createdAt: number;
  startedAt: number | null;
  round: number;
  letter: string | null;
  category: CategoryRef | null;
  /** When the current phase ends, in epoch milliseconds; null in lobby and ended. */
  deadline: number | null;
  /**
   * When the running vote's whole time is up (ADR 0193): its deadline moves back here when a player it gave only a
   * moment to come back does. Never in a snapshot. Null outside a vote; absent in a room an older pod wrote.
   */
  voteEnds?: number | null;
  /** "category:letter" pairs this game has played. */
  used: string[];
  /** Evaluated answers waiting for the vote to finish. */
  pending: PendingAnswer[] | null;
  lastResults: RoundResult | null;
  winners: string[] | null;
  /** Why the room isn't moving, for the players: "waiting_for_categories", or null. */
  notice: string | null;
  /** Failed attempts to start the next round, for the backoff. */
  startRetries: number;
  /** Once the game ended and a player asked for a new game with the same players. Absent in rooms from before ADR 0123. */
  rematch?: Rematch | null;
  /**
   * The bots' answers for a round (bot id -> answer, "" for none), decided when the round started and
   * written with it (ADR 0127). Used only for the round it names: a pod from before bots, starting a
   * round, would leave an older round's here. Never in a snapshot. Absent in rooms without bots.
   */
  botAnswers?: { round: number; answers: Record<string, string> } | null;
  /**
   * A room the synthetic canary opened (ADR 0140): its answers stay out of the answers stream (so out of
   * rarity) and out of the players' counters, and it isn't counted as an active room. The product metrics
   * count its games under canary="true", so dashboards can leave them out (ADR 0141). Absent in every other
   * room. Never in a snapshot.
   */
  synthetic?: true;
}

export interface PublicPlayer {
  id: string;
  nickname: string;
  score: number;
  strikes: number;
  eliminated: boolean;
  left: boolean;
  connected: boolean;
  /** A bot the server plays (ADR 0127); clients show it as one. */
  bot: boolean;
}

/** What every client in the room may see: no tokens, no answers of the running round. */
export interface RoomSnapshot {
  code: string;
  type: RoomType;
  phase: Phase;
  hostId: string | null;
  players: PublicPlayer[];
  round: number;
  maxRounds: number;
  letter: string | null;
  category: CategoryRef | null;
  deadline: number | null;
  serverNow: number;
  voting: Array<{ playerId: string; nickname: string; answer: string }> | null;
  lastResults: RoundResult | null;
  winners: string[] | null;
  notice: string | null;
  /** Who has moved to a new game with the same players, in the order they asked (ADR 0123): this room's player ids. */
  rematch: { players: string[] } | null;
}

/**
 * A round's result as players see it, in the snapshot and in `round:results`: without the keys the answers were
 * scored with, which are for the answers stream only (ADR 0169).
 */
export function playersResult(result: RoundResult): RoundResult {
  return { ...result, answers: result.answers.map(({ key: _key, ...line }) => line) };
}

export function snapshot(room: Room, now: number): RoomSnapshot {
  return {
    code: room.code,
    type: room.type,
    phase: room.phase,
    hostId: room.hostId,
    players: room.players.map(({ id, nickname, score, strikes, eliminated, left, connected, bot }) => ({
      id,
      nickname,
      score,
      strikes,
      eliminated,
      left,
      connected,
      bot: bot === true,
    })),
    round: room.round,
    maxRounds: room.maxRounds,
    letter: room.letter,
    category: room.category,
    deadline: room.deadline,
    serverNow: now,
    voting:
      room.phase === "voting" && room.pending
        ? room.pending
            .filter((p) => p.verdict === "unknown")
            .map(({ playerId, nickname, answer }) => ({ playerId, nickname, answer }))
        : null,
    lastResults: room.lastResults && playersResult(room.lastResults),
    winners: room.winners,
    notice: room.notice,
    rematch: room.rematch ? { players: Object.keys(room.rematch.moved) } : null,
  };
}
