// Mute and report (ADR 0134). Mute is this browser's alone: the players it hides, for the rest of the
// room, are never sent anywhere. A report goes to the game, which logs it; the page remembers whom it
// reported in this room, so the control can say so. Both start over in a new room.
import { T } from "./copy";
import type { PublicPlayer } from "./protocol";
import type { State } from "./store";

export interface Moderation {
  /** The room these lists are for; any other room starts them over. */
  room: string | null;
  muted: string[];
  reported: string[];
}

export const noModeration: Moderation = { room: null, muted: [], reported: [] };

/** The lists for `room`: kept if they're for it, empty otherwise. */
export function forRoom(m: Moderation, room: string): Moderation {
  return m.room === room ? m : { room, muted: [], reported: [] };
}

export function isMuted(state: State, playerId: string): boolean {
  return state.moderation.room === state.seat?.roomCode && state.moderation.muted.includes(playerId);
}

export function isReported(state: State, playerId: string): boolean {
  return state.moderation.room === state.seat?.roomCode && state.moderation.reported.includes(playerId);
}

/** The name the screens show for a player: theirs, or a stand-in once muted. */
export function shownName(state: State, playerId: string, nickname: string): string {
  return isMuted(state, playerId) ? T.mutedName : nickname;
}

/** An answer as the screens show it: hidden once its author is muted. "" stays "" (no answer). */
export function shownAnswer(state: State, playerId: string, answer: string): string {
  return answer && isMuted(state, playerId) ? T.hiddenAnswer : answer;
}

/** Whether this player can be muted or reported from here: someone else, a person, while seated. */
export function canModerate(state: State, p: Pick<PublicPlayer, "id" | "bot">): boolean {
  return state.seat !== null && p.id !== state.seat.playerId && !p.bot;
}
