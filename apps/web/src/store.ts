// The UI's state, changed only by this reducer. The room snapshot from the server is the truth
// (ADR 0020): the reducer adds what the server doesn't keep for this player (the connection, the
// answer being typed, the votes cast) and forgets it when a new round begins.
import { clockOffset } from "./clock";
import { forRoom, noModeration, type Moderation } from "./moderation";
import type { RoomSnapshot } from "./protocol";

export interface Seat {
  roomCode: string;
  playerId: string;
  token: string;
  nickname: string;
}

export type Connection = "offline" | "connecting" | "online" | "reconnecting";

export interface State {
  connection: Connection;
  /** Why we're reconnecting: the connection dropped, or the server is being replaced. */
  reconnectReason: "dropped" | "draining" | null;
  seat: Seat | null;
  room: RoomSnapshot | null;
  /** Server clock minus ours. */
  offset: number;
  /** The current phase's length, for the timer: the deadline it was measured for, and its ms. */
  phase: { deadline: number; ms: number } | null;
  /** The answer this player locked in for the current round, as the game stored it (ADR 0122). */
  sent: { round: number; text: string } | null;
  /** "Did you mean …?": the list word the game offered for the answer just sent (ADR 0050). */
  suggestion: { round: number; answer: string; word: string } | null;
  /** Votes this player cast in the current round: answer owner -> accept. */
  votes: { round: number; byOwner: Record<string, boolean> };
  /** An error code to show, until the next action. */
  error: string | null;
  /** We couldn't get back into the room (resume refused). */
  lost: boolean;
  /** Players this browser muted, and the ones it reported, in the room it's in (ADR 0134). */
  moderation: Moderation;
}

export type Action =
  | { type: "connecting" }
  | { type: "online" }
  | { type: "reconnecting"; reason: "dropped" | "draining" }
  | { type: "seated"; seat: Seat; room: RoomSnapshot; receivedAt: number }
  | { type: "state"; room: RoomSnapshot; receivedAt: number }
  | { type: "resumed"; seat: Seat }
  | { type: "answered"; round: number; text: string }
  | { type: "restored"; round: number; text: string }
  | { type: "suggested"; round: number; answer: string; word: string }
  | { type: "dismissSuggestion" }
  | { type: "voted"; round: number; owner: string; accept: boolean }
  | { type: "muted"; playerId: string; muted: boolean }
  | { type: "reported"; playerId: string }
  | { type: "error"; code: string }
  | { type: "clearError" }
  | { type: "lost" }
  | { type: "left" };

export const initialState: State = {
  connection: "offline",
  reconnectReason: null,
  seat: null,
  room: null,
  offset: 0,
  phase: null,
  sent: null,
  suggestion: null,
  votes: { round: 0, byOwner: {} },
  error: null,
  lost: false,
  moderation: noModeration,
};

function withRoom(state: State, room: RoomSnapshot, receivedAt: number): State {
  const offset = clockOffset(room.serverNow, receivedAt);
  // A new deadline is a new phase: its length is measured once, when it first arrives. A vote moves its own deadline
  // (ADR 0193): sooner when it needn't wait, later when a player it waited for only a moment is back. It's still the
  // same phase, so the timer keeps its squares, with more only if there's more time left than it had.
  const sameVote =
    room.phase === "voting" && state.room?.phase === "voting" && state.room.code === room.code && state.room.round === room.round;
  const left = room.deadline === null ? 0 : Math.max(0, room.deadline - room.serverNow);
  const phase =
    room.deadline === null
      ? null
      : state.phase?.deadline === room.deadline
        ? state.phase
        : { deadline: room.deadline, ms: sameVote && state.phase ? Math.max(state.phase.ms, left) : left };
  const newRound = state.room?.round !== room.round;
  return {
    ...state,
    room,
    offset,
    phase,
    sent: newRound ? null : state.sent,
    suggestion: newRound ? null : state.suggestion,
    votes: state.votes.round === room.round ? state.votes : { round: room.round, byOwner: {} },
  };
}

export function reducer(state: State, action: Action): State {
  switch (action.type) {
    case "connecting":
      return { ...state, connection: "connecting" };
    case "online":
      return { ...state, connection: "online", reconnectReason: null };
    case "reconnecting":
      return { ...state, connection: "reconnecting", reconnectReason: action.reason };
    case "seated":
      return {
        ...withRoom({ ...state, sent: null, suggestion: null, phase: null }, action.room, action.receivedAt),
        seat: action.seat,
        error: null,
        lost: false,
        // A new room (a join, a rematch) starts with no one muted; the same room keeps its lists.
        moderation: forRoom(state.moderation, action.seat.roomCode),
      };
    case "state":
      // A snapshot for another room (a late push from one we left) is ignored.
      if (state.seat && action.room.code !== state.seat.roomCode) return state;
      return withRoom(state, action.room, action.receivedAt);
    case "resumed":
      // Back in the room, with the rotated token. After a reload the page starts with no seat: the one
      // from storage comes back here, once the server has taken it. What was sent in the round stays.
      return { ...state, seat: action.seat };
    case "answered":
      // Any new answer drops the offer: it was for the answer before.
      return { ...state, sent: { round: action.round, text: action.text }, suggestion: null, error: null };
    case "restored":
      // The answer the game holds for this player, after a reload, a reconnect or a resync: shown as
      // locked in, if it's for the round on screen. An offer for that same answer stays.
      if (state.room?.round !== action.round) return state;
      if (state.sent?.round === action.round && state.sent.text === action.text) return state;
      return { ...state, sent: { round: action.round, text: action.text }, suggestion: null };
    case "suggested":
      // Kept only for the answer sent last, in the round still on screen: a late offer is dropped.
      if (state.sent?.round !== action.round || state.sent.text !== action.answer || state.room?.round !== action.round) return state;
      return { ...state, suggestion: { round: action.round, answer: action.answer, word: action.word } };
    case "dismissSuggestion":
      return { ...state, suggestion: null };
    case "voted":
      return {
        ...state,
        error: null,
        votes: {
          round: action.round,
          byOwner: { ...(state.votes.round === action.round ? state.votes.byOwner : {}), [action.owner]: action.accept },
        },
      };
    case "muted": {
      // Only for the room on screen: a tap that lands as the seat moves changes nothing.
      if (!state.seat) return state;
      const m = forRoom(state.moderation, state.seat.roomCode);
      const muted = m.muted.filter((id) => id !== action.playerId);
      return { ...state, moderation: { ...m, muted: action.muted ? [...muted, action.playerId] : muted } };
    }
    case "reported": {
      if (!state.seat) return state;
      const m = forRoom(state.moderation, state.seat.roomCode);
      if (m.reported.includes(action.playerId)) return state;
      return { ...state, error: null, moderation: { ...m, reported: [...m.reported, action.playerId] } };
    }
    case "error":
      return { ...state, error: action.code };
    case "clearError":
      return { ...state, error: null };
    case "lost":
      return { ...state, lost: true, seat: null, room: null, phase: null };
    case "left":
      return { ...initialState, connection: state.connection };
  }
}

/** This player's line in the room, if seated. */
export function me(state: State) {
  return state.room?.players.find((p) => p.id === state.seat?.playerId) ?? null;
}
